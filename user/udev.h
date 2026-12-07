#ifndef OS_UDEV_H
#define OS_UDEV_H
#include "sprint.h"
int udev_register(SpVM *vm);
int umedia_register(SpVM *vm);   /* umedia.c: the `media` module (FFmpeg), when the image is built with it */
int uvmr_register(SpVM *vm);    /* uvmr.c: the `vmr` module (the memory map of a Linux program, kept by linuxd) */
#endif
