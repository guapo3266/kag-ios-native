/*	see copyright notice in squirrel.h */
#ifndef _SQPCHEADER_H_
#define _SQPCHEADER_H_

#if defined(_MSC_VER) && defined(_DEBUG)
#include <crtdbg.h>
#endif 

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
// DieselCore patch: pull in standard headers before sqobject.h defines the `type(obj)` macro,
// which otherwise breaks modern libc++ headers (e.g. <math.h> -> <limits>).
#include <ctype.h>
#include <math.h>
#include <setjmp.h>
#include <stdarg.h>
#include <new>
//squirrel stuff
#include <squirrel.h>
#include "sqobject.h"
#include "sqstate.h"

#endif //_SQPCHEADER_H_
