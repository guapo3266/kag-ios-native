"""Check the structure of this project's single-architecture iPhone build, without extracting it."""

import argparse
import hashlib
import plistlib
import re
import struct
import sys
import zipfile
import zlib
from pathlib import Path
from xml.parsers.expat import ExpatError


APP = "Payload/KAGNativeiOS.app/"
CORE = APP + "Frameworks/KAGCore.framework/KAGCore"
CONTAINER_SETTINGS = {"LCOrientationLock": 1, "MultitaskSpecified": 1, "fixFilePickerNew": True}
LANDSCAPE = {"UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"}
MACH_HEADER = struct.Struct("<8I")
MH_EXECUTE, MH_DYLIB = 2, 6
LC_BUILD_VERSION, PLATFORM_IOS = 0x32, 2


def check_binary(archive, member, filetype):
    # arm64 alone is ambiguous on Apple Silicon. Check LC_BUILD_VERSION as well.
    with archive.open(member) as stream:
        header = stream.read(MACH_HEADER.size)
        if len(header) != MACH_HEADER.size:
            raise ValueError(f"{member}: cabecera Mach-O truncada")
        magic, cpu, _, kind, count, length, _, _ = MACH_HEADER.unpack(header)
        if (magic, cpu, kind) != (0xFEEDFACF, 0x0100000C, filetype):
            raise ValueError(f"{member}: se esperaba un binario Mach-O arm64 de tipo {filetype}")
        if not 0 < length <= 4 * 1024 * 1024 or count > length // 8:
            raise ValueError(f"{member}: tamaño de comandos Mach-O inválido")
        commands = stream.read(length)

    offset = 0
    found = False
    for _ in range(count):
        if offset + 8 > len(commands):
            raise ValueError(f"{member}: comandos Mach-O truncados")
        command, size = struct.unpack_from("<II", commands, offset)
        if size < 8 or size % 8 or offset + size > len(commands):
            raise ValueError(f"{member}: comando Mach-O inválido")
        if command == LC_BUILD_VERSION:
            if size < 24 or found:
                raise ValueError(f"{member}: LC_BUILD_VERSION inválido")
            platform, minimum, _, tools = struct.unpack_from("<4I", commands, offset + 8)
            if platform != PLATFORM_IOS:
                raise ValueError(f"{member}: se requiere iOS para dispositivo físico")
            if not 0 < minimum <= (16 << 16) or size != 24 + 8 * tools:
                raise ValueError(f"{member}: LC_BUILD_VERSION incompatible con iOS 16.0")
            found = True
        offset += size
    if not found or offset != length:
        raise ValueError(f"{member}: faltan datos de compilación de iOS")


def check_info(info):
    if not isinstance(info, dict) or info.get("CFBundleIdentifier") != "com.kagengine.nativeios":
        raise ValueError("CFBundleIdentifier distinto del configurado en project.yml")
    if info.get("CFBundleExecutable") != "KAGNativeiOS":
        raise ValueError("CFBundleExecutable inesperado")
    key = "UISupportedInterfaceOrientations"
    orientations = info.get(key + "~iphone", info.get(key))
    if not isinstance(orientations, list) or sorted(map(str, orientations)) != sorted(LANDSCAPE):
        raise ValueError("El iPhone debe admitir las dos orientaciones horizontales")
    families = info.get("UIDeviceFamily", [1])
    if not isinstance(families, list) or 1 not in families:
        raise ValueError("El paquete no admite iPhone")
    if info.get("CFBundleSupportedPlatforms", ["iPhoneOS"]) != ["iPhoneOS"]:
        raise ValueError("CFBundleSupportedPlatforms debe indicar iPhoneOS")
    minimum = info.get("MinimumOSVersion")
    if not isinstance(minimum, str) or not re.fullmatch(r"[1-9][0-9]?(?:\.[0-9]{1,2}){0,2}", minimum):
        raise ValueError("MinimumOSVersion ausente o inválido")
    if tuple(map(int, minimum.split("."))) > (16, 0, 0):
        raise ValueError(f"MinimumOSVersion exige iOS {minimum}, superior a 16.0")


def verify(path):
    with Path(path).open("rb") as source:
        with zipfile.ZipFile(source) as archive:
            names = archive.namelist()
            if len(set(names)) != len(names):
                raise ValueError("El ZIP contiene rutas duplicadas")
            apps = {name.split("/")[1] for name in names if re.match(r"Payload/[^/]+\.app/", name)}
            if apps != {"KAGNativeiOS.app"}:
                raise ValueError("Se esperaba una sola aplicación en Payload/KAGNativeiOS.app")
            bad = archive.testzip()
            if bad is not None:
                raise ValueError(f"CRC incorrecto en {bad}")
            for member in (APP + "Info.plist", APP + "KAGNativeiOS", CORE, APP + "LCAppInfo.plist"):
                if member not in names:
                    raise ValueError(f"Falta {member}")
            try:
                check_info(plistlib.loads(archive.read(APP + "Info.plist")))
                if plistlib.loads(archive.read(APP + "LCAppInfo.plist")) != CONTAINER_SETTINGS:
                    raise ValueError("LCAppInfo.plist distinto del configurado")
            except (plistlib.InvalidFileException, ExpatError) as exc:
                raise ValueError("Info.plist o LCAppInfo.plist ilegible") from exc
            check_binary(archive, APP + "KAGNativeiOS", MH_EXECUTE)
            check_binary(archive, CORE, MH_DYLIB)

        source.seek(0)
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
        return digest.hexdigest()


def main(argv=None):
    parser = argparse.ArgumentParser(description="Comprueba la estructura de la IPA de KAG Native.")
    parser.add_argument("ipa", type=Path)
    args = parser.parse_args(argv)
    try:
        digest = verify(args.ipa)
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile, zlib.error, EOFError) as exc:
        print(f"Error al verificar {args.ipa.name}: {exc}", file=sys.stderr)
        return 1
    print("Estructura de la IPA verificada. La firma y la ejecución en iPhone quedan fuera de esta prueba.")
    print(f"SHA-256  {digest}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
