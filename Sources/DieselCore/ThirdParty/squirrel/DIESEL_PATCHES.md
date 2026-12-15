# Squirrel 2.2.4 in DieselCore

Source: the official Squirrel 2.2.4 stable release (`SQUIRREL2_2_4_stable`), zlib-style licence
in `COPYRIGHT`. Every change below is marked in the code with a `DieselCore patch` comment.

## Why the patches exist

Diesel games ship scripts compiled to bytecode by a **32-bit** Squirrel build (`SQInteger` and
`SQFloat` are 4 bytes; the `SCRP` container wraps a `FA FA RIQS` stream with 4-byte integers).
DieselCore must load that bytecode unchanged on 64-bit hosts (arm64 iPhone, x86-64 test
machines), so the interpreter keeps 32-bit `SQInteger`/`SQFloat` while pointers are 64-bit.
Stock 2.2.4 assumes `sizeof(SQInteger) == sizeof(void*)` unless `_SQ64` is defined, and `_SQ64`
would change the bytecode layout.

## Patches

| File | Change |
| --- | --- |
| `include/squirrel.h` | `_SQ64` is never switched on automatically (32-bit `SQInteger`/`SQFloat`, bytecode compatible). On 64-bit hosts `SQRawObjectVal` is 64 bits wide (table keys compare raw values, which must cover a whole pointer) and `SQ_OBJECT_RAWINIT()` zeroes it before 32-bit values are stored, as the original `SQUSEDOUBLE` build does. |
| `squirrel/squtils.h` | Declares the `sq_vm_malloc`/`sq_vm_realloc`/`sq_vm_free` allocator before `sqvector` uses it: modern compilers resolve names in templates at definition time. |
| `squirrel/sqtable.h` | `hashptr` hashes pointers through `size_t` instead of the 32-bit `SQInteger`. |
| `squirrel/sqobject.h` | `SQObjectPtr::operator=` for integers and floats runs `SQ_OBJECT_RAWINIT()` first. |
| `squirrel/sqcompiler.cpp` | Constants built by the compiler start from a zeroed raw view (two places), so equal constants compare equal. |
| `squirrel/sqapi.cpp` | `sq_newthread` copies the parent VM's foreign pointer: coroutines and tasks reach the host (DieselVM) like the main thread. |
| `squirrel/sqbaselib.cpp` | `thread_call` passes `SQTrue` for `raiseerror` (matching `thread_wakeup`) so coroutine startup errors invoke the VM error handler and surface their inner stack trace instead of silently swallowing it. |
| `squirrel/sqpcheader.h`, `sqvm.cpp`, `sqbaselib.cpp`, `sqcompiler.cpp`, `sqdebug.cpp`, `sqlexer.cpp` | Include standard C/C++ headers (`<math.h>`, `<stdlib.h>`, `<ctype.h>`, `<stdarg.h>`, `<setjmp.h>`) before `sqobject.h` defines the `type(obj)` macro, avoiding macro expansion collisions inside modern libc++ headers (such as `<limits>` pulled in by `<math.h>`). |
| `squirrel/sqopcodes.h`, `sqfuncstate.cpp`, `sqvm.cpp` | Adds custom Diesel VM opcode `_OP_TOSTRING = 0x3D` (`ToString(STK(arg1), TARGET)`), used by precompiled Diesel scripts for string coercion and relative coordinates. |

## Files left out

* `sqstdlib/sqstdio.cpp`, `sqstdlib/sqstdsystem.cpp`, `include/sqstdsystem.h`: scripts must not
  touch the real file system or run processes. File access goes through DieselCore's sandboxed
  `SQFile` and the archive instead.
* `include/sqstdio.h` is kept **header only**, because `sqstdblob.cpp` and `sqstdstream.cpp`
  include it for type declarations; nothing from `sqstdio.cpp` is compiled or registered.
* The `sq` shell, samples, documentation and makefiles of the release.

## Verifying

`python tools/run_dieselcore_tests.py` builds this copy with g++ or clang++ and runs the DieselCore
suite (bytecode layout, 32-bit integers on a 64-bit host, serializer round trips, coroutines).
