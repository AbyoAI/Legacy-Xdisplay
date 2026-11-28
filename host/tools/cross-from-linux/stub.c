#include <stdint.h>
uintptr_t _Unwind_GetTextRelBase(void *c) { (void)c; return 0; }
uintptr_t _Unwind_GetDataRelBase(void *c) { (void)c; return 0; }
void _Unwind_SetGR(void *c, int i, uintptr_t v) { (void)c; (void)i; (void)v; }
void _Unwind_SetIP(void *c, uintptr_t v) { (void)c; (void)v; }
int _GCC_specific_handler(void *a, void *b, void *c, void *d, void *p) { (void)a; (void)b; (void)c; (void)d; (void)p; return 1; }
uintptr_t _Unwind_GetIPInfo(void *c, int *before) { (void)c; if (before) *before = 0; return 0; }
void *_Unwind_GetLanguageSpecificData(void *c) { (void)c; return 0; }
uintptr_t _Unwind_GetRegionStart(void *c) { (void)c; return 0; }
void _Unwind_Resume(void *e) { (void)e; __builtin_trap(); }
int _Unwind_RaiseException(void *e) { (void)e; return 5; }
void _Unwind_DeleteException(void *e) { (void)e; }
uintptr_t _Unwind_GetIP(void *c) { (void)c; return 0; }
void *_Unwind_FindEnclosingFunction(void *p) { (void)p; return 0; }
int _Unwind_Backtrace(void *f, void *a) { (void)f; (void)a; return 5; }
