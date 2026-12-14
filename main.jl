include("functions.jl")

using InteractiveUtils

const DEFAULT_ARRAY_SIZE = 1000
const DEFAULT_MATRIX_SIZE = 1000
const DEFAULT_VECTOR_SIZE = 1000 * 1000
const ELEMENT_TYPES = (Float64, Float32, Int64, Int32)

function get_array_types()
    if VERSION >= v"1.11"
        return (Matrix, Vector, Memory)
    else
        return (Matrix, Vector)
    end
end

# Argument types of the (first) method of `func`, handling `where` clauses
function method_argtypes(func)
    method_sig = methods(func)[1].sig
    return [Base.rewrap_unionall(t, method_sig) for t in Base.unwrap_unionall(method_sig).parameters[2:end]]
end

#Check if the function is compatible with the array type
function is_array_type_compatible(func, ArrayType)
    argtypes = method_argtypes(func)
    for argtype in argtypes
        if (argtype <: AbstractArray) && !(ArrayType <: argtype)
            return false
        end
    end
    return true
end

# `Base.Experimental.Const` is only defined for `Array`, skip `_const` variants for
# all other array types (e.g. `Memory`)
function should_skip_test(func_name::String, ArrayType)
    return contains(func_name, "_const") && !(ArrayType <: Array)
end


function get_all_functions(mod::Module)
    name = names(mod, all=true)
    return filter(x->x isa Function, map(x->getglobal(mod, x), name))[3:end]
end
# Simple type signature function
function get_type_signature(func, T, ArrayType)
    argtypes = method_argtypes(func)
    concrete_types = []
    for argtype in argtypes
        if !(argtype <: AbstractArray) && isconcretetype(argtype)
            #scalar
            push!(concrete_types, argtype)
        elseif !(argtype <: AbstractArray) && T <: argtype
            # abstract scalar (e.g. `::Number`): use the element type
            push!(concrete_types, T)
        elseif argtype <: AbstractArray && ArrayType <: argtype
            push!(concrete_types, ArrayType{T})
        else
            error("Unsupported type: $argtype for function $func with element type $T and array type $ArrayType")
        end
    end
    return Tuple(concrete_types)
end

function get_llvm_for_function(func, T, ArrayType)
    is_array_type_compatible(func, ArrayType) || return nothing
    type_sig = get_type_signature(func, T, ArrayType)
    io = IOBuffer()
    code_llvm(io, func, type_sig, raw=true, dump_module=true)
    code = String(take!(io))
    return code
end

function build_args_for_function(func, T, ArrayType)
    is_array_type_compatible(func, ArrayType) || return nothing
    type_sig = get_type_signature(func, T, ArrayType)
    vector_size = DEFAULT_VECTOR_SIZE
    matrix_size = DEFAULT_MATRIX_SIZE
    args = []
    for type in type_sig
        if type <: AbstractArray
            if type <: AbstractMatrix
                push!(args, fill!(ArrayType{T}(undef, DEFAULT_MATRIX_SIZE, DEFAULT_MATRIX_SIZE), one(T)))
            else
                push!(args, fill!(ArrayType{T}(undef, DEFAULT_VECTOR_SIZE), one(T)))
            end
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
function test_function(func, T, ArrayType)
    args = build_args_for_function(func, T, ArrayType)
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
    for func in functions
        for T in ELEMENT_TYPES
            for ArrayType in get_array_types()
                if should_skip_test(string(func), ArrayType) || is_array_type_compatible(func, ArrayType) == false
                    continue
                end
                test_function(func, T, ArrayType)
                println("$func($T, $ArrayType): PASS")
            end
        end
    end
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
        array_types = get_array_types()

        total_tests = 0
        vectorized_count = 0

        for func in functions

            for T in element_types
                for ArrayType in array_types
                    if should_skip_test(string(func), ArrayType) || is_array_type_compatible(func, ArrayType) == false
                        continue
                    end
                    total_tests += 1

                    try
                        llvm_ir = get_llvm_for_function(func, T, ArrayType)
                        vectorized = is_vectorized(llvm_ir)

                        if vectorized
                            vectorized_count += 1
                        end

                        array_type_str = string(ArrayType)
                        status = vectorized ? "YES" : "NO"
                        func_name_padded = rpad(string(func), 25)

                        println(file, "$func_name_padded\t$T\t\t$array_type_str{$T}\t$status")
                        println("$func($T, $array_type_str): $status")

                    catch e
                        println(file, "$func\t\t$T\t\t$ArrayType{$T}\tERROR: $e")
                        println("$func($T, $ArrayType): ERROR - $e")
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
        run_smoke_tests()
    elseif "--correctness" in ARGS
        run_correctness_tests()
    end
end