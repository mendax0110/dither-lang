#if DITHER_VID_USE_AVFOUNDATION
#include "impl_avfoundation.h"
#elif DITHER_VID_USE_DIRECTSHOW
#include "impl_directshow.c"
#elif DITHER_VID_USE_STUB
#include "impl_stub.c"
#endif