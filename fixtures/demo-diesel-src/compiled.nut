// Fuente de fixtures/demo-diesel/media/script/compiled.nut (bytecode SCRP de 32 bits).
// Regenerar: python tools/run_dieselcore_tests.py --sqcompile fixtures/demo-diesel-src/compiled.nut fixtures/demo-diesel/media/script/compiled.nut --source-name media/script/compiled.nut
function Compiled(x) {
    local total = 0;
    for (local i = 0; i < 6; i++) total += x;
    return total;
}

CompiledTable <- { answer = 42, name = "bytecode" }
