#include <locale.h>
#include <stdlib.h>
#include <time.h>

#ifdef __linux__
#include <sys/ioctl.h>
#include <linux/kd.h>
#elif defined(__FreeBSD__)
#include <sys/ioctl.h>
#include <sys/kbio.h>
#include <dev/acpica/acpiio.h>

#define _INTL_REDIRECT_MACROS
#include <libintl.h>
#endif
