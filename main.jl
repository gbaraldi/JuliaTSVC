include("functions.jl")

using InteractiveUtils

# Sizes of the arrays of the smoke tests, as `LEN_2D` and `LEN_1D` in TSVC_2
const DEFAULT_MATRIX_SIZE = 256
const DEFAULT_VECTOR_SIZE = 32000

# Kernels whose array arguments must have other sizes than the defaults: the sizes of
# their first array arguments (the others get the defaults), by kernel name (without
# suffixes such as `_const`). `flat_2d_array` holds a whole matrix, as in TSVC_2.
const SMOKE_ARRAY_SIZES = let M = DEFAULT_MATRIX_SIZE, V = DEFAULT_VECTOR_SIZE
    Dict(
        "s125" => ((M * M,),),
        "s126" => ((M * M,),),
        "s141" => ((M * M,),),
        "s343" => ((M * M,),),
        "s256" => ((M,), (M, M), (M, M), (M,)),
        "s257" => ((M,), (M, M), (M, M)),
        "s258" => ((M,), (M,), (M,), (M,), (M,), (M, M)),
        "s422" => ((V + 8,), (V,)),
        "s423" => ((V + 63,), (V,)),
        "s424" => ((V + 63,), (V,)),
    )
end

# Kernels which store non-integer values (e.g. `x * 0.999`) in their arrays, so they can't
# run with integer element types
const FLOAT_ONLY_KERNELS = ("s255", "s292", "s2111", "s317")

kernel_name(func) = first(split(string(func), '_'))
const ELEMENT_TYPES = (Float64, Float32, Int64, Int32)

function get_array_types()
    if VERSION >= v"1.11"
        return (Matrix, Vector, Memory)
    else
        return (Matrix, Vector)
    end
end

# The array types that can stand in for `ArrayType` in arguments which don't accept it,
# e.g. a matrix argument of a kernel which also takes vectors, in order of preference.
function array_family(ArrayType)
    ArrayType <: Array && return (ArrayType, Vector, Matrix)
    return (ArrayType,)
end

# Argument types of the (first) method of `func`, handling `where` clauses
function method_argtypes(func)
    method_sig = methods(func)[1].sig
    return [Base.rewrap_unionall(t, method_sig) for t in Base.unwrap_unionall(method_sig).parameters[2:end]]
end

# The concrete type of an array argument declared as `argtype`: `ArrayType`, or another
# type of its family when `argtype` has a different number of dimensions, with element
# type `T`, or `Int` for index arrays (e.g. `::AbstractVector{<:Int}`). `nothing` if no
# such type is accepted.
function array_argument_type(argtype, T, ArrayType)
    for A in array_family(ArrayType), E in (T, Int)
        A{E} <: argtype && return A{E}
    end
    return nothing
end

"""
    get_type_signature(func, T, ArrayType)

The argument types to compile `func` for, with element type `T` and arrays of type
`ArrayType` (or of its family, see `array_family`), or `nothing` if `func` takes no
argument of type `ArrayType`, or has an argument which can't be given a concrete type.
"""
function get_type_signature(func, T, ArrayType)
    concrete_types = Type[]
    for argtype in method_argtypes(func)
        if argtype <: AbstractArray
            type = array_argument_type(argtype, T, ArrayType)
            type === nothing && return nothing
            push!(concrete_types, type)
        elseif isconcretetype(argtype)
            #scalar
            push!(concrete_types, argtype)
        elseif T <: argtype
            # abstract scalar (e.g. `::Number`): use the element type
            push!(concrete_types, T)
        else
            return nothing
        end
    end
    # Arguments of other types of the family are only there to go with `ArrayType`
    any(t -> t <: ArrayType, concrete_types) || return nothing
    return Tuple(concrete_types)
end

# The array types of a signature, for reports, e.g. "Vector{Float64}, Matrix{Float64}"
array_types_label(type_sig) = join(unique(string(t) for t in type_sig if t <: AbstractArray), ", ")

# `Base.Experimental.Const` is only defined for `Array`, skip `_const` variants for
# all other array types (e.g. `Memory`)
function should_skip_test(func_name::String, type_sig)
    return contains(func_name, "_const") && !all(t -> !(t <: AbstractArray) || t <: Array, type_sig)
end

"""
    get_test_signatures(func, T)

The distinct signatures to test `func` with, for element type `T`, one per array type of
`get_array_types()` that `func` accepts (a kernel taking both vectors and matrices gets
the same signature for `Vector` and `Matrix`, and is tested once).
"""
function get_test_signatures(func, T)
    signatures = []
    for ArrayType in get_array_types()
        type_sig = get_type_signature(func, T, ArrayType)
        (type_sig === nothing || type_sig in signatures) && continue
        should_skip_test(string(func), type_sig) && continue
        push!(signatures, type_sig)
    end
    return signatures
end

# The kernels of `mod`: all its functions but `eval` and `include`
function get_all_functions(mod::Module)
    functions = filter(x -> x isa Function, map(x -> getglobal(mod, x), names(mod, all=true)))
    return filter(f -> !(nameof(f) in (:eval, :include)), functions)
end

function get_llvm_for_function(func, type_sig)
    io = IOBuffer()
    code_llvm(io, func, type_sig, raw=true, dump_module=true)
    code = String(take!(io))
    return code
end

# Arguments of types `type_sig` for `func`. Arrays are filled with ones, which are also
# valid indices for the index arrays of the kernels (e.g. `b[ip[i]]`).
function build_args_for_function(func, type_sig)
    sizes = Iterators.Stateful(get(SMOKE_ARRAY_SIZES, kernel_name(func), ()))
    args = []
    for type in type_sig
        if type <: AbstractArray
            default_size = type <: AbstractMatrix ? (DEFAULT_MATRIX_SIZE, DEFAULT_MATRIX_SIZE) : (DEFAULT_VECTOR_SIZE,)
            dims = something(iterate(sizes), (default_size,))[1]
            push!(args, fill!(type(undef, dims...), one(eltype(type))))
        else
            if type <: Int
                push!(args, rand(1:3))
            else
                push!(args, rand(type))
            end
        end
    end
    return Tuple(args)
end

#this doesn't test if the function does what it's supposed to do, just that it runs
function test_function(func, type_sig)
    args = build_args_for_function(func, type_sig)
    func(args...)
end

# A vector type with at least 2 lanes, e.g. `<4 x double>` or `<vscale x 2 x i64>`.
const VECTOR_TYPE = r"<(?:vscale x )?(\d+) x [^>]+>"
has_vector_value(line) = any(m -> parse(Int, m[1]) >= 2, eachmatch(VECTOR_TYPE, line))

# Split the body of each function in the module into basic blocks: a vector of
# `(label, lines)` per function, in the order they are printed.
function basic_blocks(llvm_ir::AbstractString)
    functions = Vector{Vector{Tuple{String,Vector{String}}}}()
    blocks = nothing
    for line in eachsplit(llvm_ir, '\n')
        if startswith(line, "define ")
            blocks = [("", String[])]
        elseif blocks !== nothing
            if startswith(line, "}")
                push!(functions, blocks)
                blocks = nothing
            elseif (m = match(r"^([\w.\-\"$]+):", line)) !== nothing
                push!(blocks, (strip(m[1], '"'), String[]))
            elseif startswith(line, ' ')
                push!(last(blocks)[2], line)
            end
        end
    end
    return functions
end

# Whether the loop metadata node `id` (transitively) contains `llvm.loop.isvectorized`.
function loop_is_vectorized(metadata::Dict{String,String}, id::AbstractString, seen=Set{String}())
    id = String(id)
    id in seen && return false
    push!(seen, id)
    node = get(metadata, id, "")
    occursin("!\"llvm.loop.isvectorized\", i32 1", node) && return true
    return any(m -> loop_is_vectorized(metadata, m.match, seen), eachmatch(r"!\d+", node))
end

"""
    is_vectorized(llvm_ir) -> Bool

Whether LLVM's loop vectorizer produced a vector loop in the optimised module `llvm_ir`
(printed with `raw=true, dump_module=true`), i.e. whether there is:

* a loop whose `!llvm.loop` metadata contains `llvm.loop.isvectorized` and whose blocks
  operate on vector values (this excludes the scalar remainder loop, which also gets
  `llvm.loop.isvectorized`, and loops which were only interleaved), or
* a `vector.body` block which operates on vector values (a vector loop which was later
  fully unrolled has no `!llvm.loop` metadata anymore).

Vector code outside of vectorised loops, e.g. from the SLP vectorizer, doesn't count.
"""
function is_vectorized(llvm_ir::AbstractString)
    metadata = Dict{String,String}()
    for m in eachmatch(r"^(!\d+) = (.*)$"m, llvm_ir)
        metadata[m[1]] = m[2]
    end
    for blocks in basic_blocks(llvm_ir)
        labels = first.(blocks)
        for (latch, (label, lines)) in enumerate(blocks)
            if startswith(label, "vector.body") && any(has_vector_value, lines)
                return true
            end
            isempty(lines) && continue
            terminator = last(lines)
            m = match(r"!llvm\.loop (!\d+)", terminator)
            (m === nothing || !loop_is_vectorized(metadata, m[1])) && continue
            # The loop header is the target of the back edge: the successor of the latch
            # printed at or before it.
            targets = [strip(t[1], '"') for t in eachmatch(r"label %([\w.\-\"$]+)", terminator)]
            header = minimum((something(findfirst(==(t), labels), typemax(Int)) for t in targets); init=typemax(Int))
            header <= latch || continue
            any(has_vector_value, Iterators.flatten(blocks[i][2] for i in header:latch)) && return true
        end
    end
    return false
end

# Print version information
function print_version_info()
    println("Julia version: ", VERSION)
    if VERSION >= v"1.11"
        println("Memory type testing enabled")
        println("Note: _const variants will be skipped for Memory arrays (Const() not supported)")
    else
        println("Memory type testing disabled (requires Julia 1.11+)")
    end
end

# Smoke test for all functions
function run_smoke_tests()
    functions = get_all_functions(Functions)
    failures = String[]
    for func in functions
        for T in ELEMENT_TYPES
            T <: Integer && kernel_name(func) in FLOAT_ONLY_KERNELS && continue
            for type_sig in get_test_signatures(func, T)
                label = "$func($(array_types_label(type_sig)))"
                try
                    test_function(func, type_sig)
                    println("$label: PASS")
                catch e
                    println("$label: FAIL - ", sprint(showerror, e))
                    push!(failures, label)
                end
            end
        end
    end
    println("\n$(length(failures)) failures", isempty(failures) ? "" : ":")
    foreach(println, failures)
    return isempty(failures)
end

function run_correctness_tests()
    println("Running correctness tests for functions1.jl")
    println("="^80)
    include("test1.jl")
    println("\nRunning correctness tests for functions2.jl")
    println("="^80)
    include("test2.jl")
end

function analyze_vectorization()
    output_file = "vectorization_analysis_results.txt"

    open(output_file, "w") do file
        println(file, "TSVC Vectorization Analysis Results")
        println(file, "=" ^ 80)
        print_version_info()
        if VERSION >= v"1.11"
            println(file, "NOTE: Memory type testing enabled (Julia 1.11+)")
            println(file, "      _const variants skipped for Memory (Const() not supported)")
            println(file, "=" ^ 80)
        end
        println(file, "Function\t\t\tType\t\tArray Type\tVectorized")
        println(file, "=" ^ 80)

        functions = get_all_functions(Functions)
        element_types = ELEMENT_TYPES

        total_tests = 0
        vectorized_count = 0

        for func in functions

            for T in element_types
                for type_sig in get_test_signatures(func, T)
                    total_tests += 1
                    array_types_str = array_types_label(type_sig)

                    try
                        llvm_ir = get_llvm_for_function(func, type_sig)
                        vectorized = is_vectorized(llvm_ir)

                        if vectorized
                            vectorized_count += 1
                        end

                        status = vectorized ? "YES" : "NO"
                        func_name_padded = rpad(string(func), 25)

                        println(file, "$func_name_padded\t$T\t\t$array_types_str\t$status")
                        println("$func($T, $array_types_str): $status")

                    catch e
                        println(file, "$func\t\t$T\t\t$array_types_str\tERROR: $e")
                        println("$func($T, $array_types_str): ERROR - $e")
                    end
                end
            end
            println(file, "-" ^ 40)
        end


        println(file, "\nOVERALL SUMMARY:")
        println(file, "=" ^ 80)
        println(file, "Total tests: $total_tests")
        println(file, "Vectorized: $vectorized_count")
        println(file, "Not vectorized: $(total_tests - vectorized_count)")
        println(file, "Overall vectorization rate: $(round(vectorized_count/total_tests * 100, digits=2))%")

        # Print to console
        println("\n" * "=" ^ 80)

        println("\nOVERALL SUMMARY:")
        println("Total tests: $total_tests")
        println("Vectorized: $vectorized_count")
        println("Not vectorized: $(total_tests - vectorized_count)")
        println("Overall vectorization rate: $(round(vectorized_count/total_tests * 100, digits=2))%")
    end

    println("\nResults written to $output_file")
end

# Parse command line arguments
# --vectorize to run the vectorization analysis
# --smoke to run the tests
# --correctness to run correctness tests
if !isinteractive()
    if "--vectorize" in ARGS
        analyze_vectorization()
    elseif "--smoke" in ARGS
        run_smoke_tests() || exit(1)
    elseif "--correctness" in ARGS
        run_correctness_tests()
    end
end