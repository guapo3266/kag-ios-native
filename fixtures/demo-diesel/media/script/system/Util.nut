// Importado como Import("System/util.nut"): la búsqueda no distingue mayúsculas.
UtilLoaded <- true;

function UtilGreeting() {
    return "Hola desde DieselCore. ";
}

function UtilClamp(v, lo, hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}
