# Sprint OS: a bootable ISO. The kernel (ring 0) is the Sprint interpreter running os/sprint/*.sp; every
# user process (ring 3) is a static-PIE build of the same interpreter running os/user/*.sp.
# Needs: musl-gcc (musl-tools), grub-mkrescue + grub-pc-bin + xorriso + mtools, and qemu for `os-test`.
OSB      := $(BUILD)/os
OSCC     := musl-gcc
# the OS binaries get the same warnings as the host build (Makefile: WARN, every one an error) plus the ones only a freestanding build can use
OSWARN   := $(STD) $(WARN) -Wswitch-default -Wswitch-enum
OSCOMMON := $(OSWARN) $(call cc-opt,-fstrict-flex-arrays=3) -Wlarger-than=33554432 -O2 -g -Isrc -Ios/kernel -fno-stack-protector -fno-delete-null-pointer-checks -fwrapv \
            -ftrivial-auto-var-init=zero -DNDEBUG_SP
OSKFLAGS := $(OSCOMMON) -static -fno-pie -fno-pic -mno-red-zone -DSP_OS
OSUFLAGS := $(OSCOMMON) -fPIE -DSP_OS_USER
CORE_SRC := $(FRONT_SRC) $(RUNTIME_SRC) $(LIB_SRC)
OSKSRC   := $(CORE_SRC) os/kernel/kmain.c os/kernel/hw.c os/kernel/cpu.c os/kernel/smp.c os/kernel/shared.c
OSUSRC   := $(CORE_SRC) os/user/umain.c os/user/udev.c os/user/umedia.c os/user/uvmr.c
# FFmpeg (tools/build_ffmpeg.sh builds it static against musl): with it the user processes get the `media` module (audio, video and still images of nearly every format)
FFDIR    ?= $(abspath $(CURDIR)/../ff/ffmpeg-7.1)
FFLIBS   := $(FFDIR)/libavformat/libavformat.a $(FFDIR)/libavcodec/libavcodec.a $(FFDIR)/libswscale/libswscale.a $(FFDIR)/libswresample/libswresample.a $(FFDIR)/libavutil/libavutil.a
HAVE_FF  := $(wildcard $(FFDIR)/libavcodec/libavcodec.a)
OSKOBJ   := $(patsubst %.c,$(OSB)/k/%.o,$(OSKSRC)) $(OSB)/k/bundled.o $(OSB)/boot.o $(OSB)/cpu_s.o $(OSB)/isr_stubs.o $(OSB)/ap_tramp.o $(OSB)/initrd.o
OSUOBJ   := $(patsubst %.c,$(OSB)/u/%.o,$(OSUSRC)) $(OSB)/u/bundled.o
OSKSP    := $(sort $(wildcard os/sprint/*.sp))
# os/user is sorted into folders (server, lib, app, system, test) and the device drivers live in os/drivers/ (they need nothing but uio); modules are still found by file name alone, so a name may be used once
OSUSP    := $(sort $(wildcard os/user/*/*.sp) $(wildcard os/drivers/*.sp) $(wildcard examples/doom/doom_*.sp examples/doom/client/*.sp))
ifneq ($(words $(sort $(notdir $(OSUSP)))),$(words $(OSUSP)))
$(error two files in os/user have the same name: $(filter-out $(sort $(notdir $(OSUSP))),$(notdir $(OSUSP))))
endif

# ---- Sprint sources embedded in each binary ----
$(OSB)/k/bundled.c: tools/embedsrc.c $(STDSRC) $(GEN)/gui.sp $(OSKSP) Makefile os/os.mk
	@mkdir -p $(OSB)/k
	$(CC) -O1 -o $(OSB)/embedsrc tools/embedsrc.c
	$(OSB)/embedsrc $@ gui=$(GEN)/gui.sp $(foreach f,$(STDSRC) $(OSKSP),$(basename $(notdir $(f)))=$(f))

$(OSB)/u/bundled.c: tools/embedsrc.c $(STDSRC) $(GEN)/gui.sp $(OSUSP) Makefile os/os.mk
	@mkdir -p $(OSB)/u
	$(CC) -O1 -o $(OSB)/embedsrc tools/embedsrc.c
	$(OSB)/embedsrc $@ gui=$(GEN)/gui.sp $(foreach f,$(STDSRC) $(OSUSP),$(basename $(notdir $(f)))=$(f))

$(OSB)/k/%.o: %.c src/sp.h src/sprint.h os/kernel/kernel.h Makefile os/os.mk
	@mkdir -p $(dir $@)
	$(OSCC) $(OSKFLAGS) -c -o $@ $<
$(OSB)/k/bundled.o: $(OSB)/k/bundled.c src/sp.h
	$(OSCC) $(OSKFLAGS) -c -o $@ $<

$(OSB)/u/%.o: %.c src/sp.h src/sprint.h os/kernel/kernel.h Makefile os/os.mk
	@mkdir -p $(dir $@)
	$(OSCC) $(OSUFLAGS) -c -o $@ $<
$(OSB)/u/bundled.o: $(OSB)/u/bundled.c src/sp.h
	$(OSCC) $(OSUFLAGS) -c -o $@ $<

# ---- user program (ring 3): static-PIE, loaded by the kernel's ELF loader written in Sprint ----
ifneq ($(HAVE_FF),)
$(OSB)/u/os/user/umedia.o: os/user/umedia.c src/sp.h src/sprint.h os/user/udev.h Makefile os/os.mk
	@mkdir -p $(dir $@)
	$(OSCC) -O2 -g -fPIE -DSP_OS_USER -DHAVE_FFMPEG -Isrc -I$(FFDIR) -c -o $@ $<
OSULIBS := $(FFLIBS)
endif
$(OSB)/userland.elf: $(OSUOBJ) $(OSULIBS) os/tools/link_userland.sh
	sh os/tools/link_userland.sh $(OSCC) $@ $(OSUOBJ) $(OSULIBS)

# ---- kernel ----
$(OSB)/boot.o: os/boot/boot.S
	@mkdir -p $(OSB)
	$(OSCC) -static -fno-pie -c -o $@ $<

$(OSB)/cpu_s.o: os/kernel/cpu.S os/kernel/cpu_defs.h
	@mkdir -p $(OSB)
	$(OSCC) -static -fno-pie -c -o $@ $<

$(OSB)/isr_stubs.o: os/kernel/isr_stubs.S
	@mkdir -p $(OSB)
	$(OSCC) -static -fno-pie -c -o $@ $<

$(OSB)/ap_tramp.o: os/kernel/ap_tramp.S
	@mkdir -p $(OSB)
	$(OSCC) -static -fno-pie -c -o $@ $<

$(OSB)/initrd.o: os/kernel/initrd.S $(OSB)/userland.elf
	@mkdir -p $(OSB)
	$(OSCC) -static -fno-pie -I$(OSB) -c -o $@ $<

$(OSB)/kernel.elf: $(OSKOBJ) os/link.ld
	$(OSCC) -static -nostartfiles -fno-pie -no-pie -Wl,-T,os/link.ld -Wl,-z,max-page-size=4096 -Wl,-q -o $@ $(OSKOBJ) -lgcc
	objcopy -R '.rela*' -O elf32-i386 $@ $(OSB)/kernel32.elf   # kernel.elf keeps its relocations (-q): the UEFI loader relocates the kernel

$(OSB)/sprintos.iso: $(OSB)/kernel.elf os/boot/grub.cfg
	rm -rf $(OSB)/iso && mkdir -p $(OSB)/iso/boot/grub
	cp $(OSB)/kernel32.elf $(OSB)/iso/boot/kernel.elf
	cp os/boot/grub.cfg $(OSB)/iso/boot/grub/grub.cfg
	grub-mkrescue -o $@ $(OSB)/iso >/dev/null 2>&1

# the same kernel, booting the self-test program instead of the desktop
$(OSB)/sprintos-test.iso: $(OSB)/kernel.elf os/boot/grub-test.cfg
	rm -rf $(OSB)/isot && mkdir -p $(OSB)/isot/boot/grub
	cp $(OSB)/kernel32.elf $(OSB)/isot/boot/kernel.elf
	cp os/boot/grub-test.cfg $(OSB)/isot/boot/grub/grub.cfg
	grub-mkrescue -o $@ $(OSB)/isot >/dev/null 2>&1

# the boot menu of the user-facing images (see os/boot/boot_menu.sp): TIMEOUT;label|command line;...   Test images use one fixed command line.
OS_MENU  := 3;Sprint OS desktop|init=boot;Sprint OS self-test (serial log)|init=init;Sprint OS desktop, quiet (no serial log)|init=boot quiet

# ---- the same kernel booted by the bootloader written in Sprint (os/boot/sprintboot.sp): a raw disk image, no GRUB ----
$(OSB)/sprintos.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ '$(OS_MENU)'
# the Doom image (needs the Sprint-Doom checkout in examples/doom): boots into init=doomboot (the desktop with the Doom client started), for `make os-doom-test`
$(OSB)/sprintos-doom.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=doomboot"
$(OSB)/sprintos-test.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=init"

# ---- UEFI: a GPT disk image with an EFI System Partition, loader and image generator written in Sprint (os/boot/uefiboot.sp) ----
# the kernel is relocatable (kernel.elf keeps its relocations): the loader picks a free block, the table comes from the 64-bit kernel.elf
UEFI_SP  := os/boot/uefiboot.sp os/boot/uefi_loader.sp os/boot/elf32.sp os/boot/uefi_pe.sp os/boot/diskimg.sp os/boot/boot_menu.sp os/boot/sha256_asm.sp os/boot/authenticode.sp os/boot/bn.sp os/boot/der.sp stdlib/asm.sp
$(OSB)/sprintos-uefi.img: $(OSB)/kernel.elf $(UEFI_SP) $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/uefiboot.sp $(OSB)/kernel32.elf $@ '$(OS_MENU)' $(OSB)/kernel.elf
$(OSB)/sprintos-uefi-test.img: $(OSB)/kernel.elf $(UEFI_SP) $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/uefiboot.sp $(OSB)/kernel32.elf $@ "init=init" $(OSB)/kernel.elf

# ---- hybrid: one disk image that boots under BIOS and under UEFI (os/boot/hybridboot.sp) ----
HYBRID_SP := os/boot/hybridboot.sp os/boot/bios_loader.sp os/boot/uefi_loader.sp os/boot/elf32.sp os/boot/uefi_pe.sp os/boot/diskimg.sp os/boot/boot_menu.sp os/boot/sha256_asm.sp os/boot/authenticode.sp os/boot/bn.sp os/boot/der.sp stdlib/asm.sp
$(OSB)/sprintos-hybrid.img: $(OSB)/kernel.elf $(HYBRID_SP) $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/hybridboot.sp $(OSB)/kernel32.elf $@ '$(OS_MENU)' $(OSB)/kernel.elf
$(OSB)/sprintos-hybrid-test.img: $(OSB)/kernel.elf $(HYBRID_SP) $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/hybridboot.sp $(OSB)/kernel32.elf $@ "init=init" $(OSB)/kernel.elf

# (os-explorer-test is at the end)
.PHONY: os-ai-test os-lockbench os-gpu3d-resize-test os-gpu-resize-test os-video-gpu-test os-mc-gui-test os-mc-gpu-test os-egl-test os-drm-test os-gpu3d-test os-media-test os-audio-test os-usb-test os-jvm-test os-guard-test os-explorer-test os-linux-test os os-check os-kernel os-user os-iso os-run os-test os-img os-img-run os-img-test os-uefi os-uefi-run os-uefi-test os-hybrid os-hybrid-run os-hybrid-uefi-run os-hybrid-test
# `make os`: check the tools, then build the bootable ISO
os: os-check os-iso
	@echo "ISO ready: $(OSB)/sprintos.iso   (try: make os-run)"
os-check:
	@miss=""; for t in musl-gcc grub-mkrescue xorriso mformat; do command -v $$t >/dev/null 2>&1 || miss="$$miss $$t"; done; \
	if [ -n "$$miss" ]; then echo "make os: missing:$$miss"; echo "  Debian/Ubuntu: sudo apt install musl-tools grub-pc-bin xorriso mtools   (qemu-system-x86 to run it)"; exit 1; fi
os-kernel: $(OSB)/kernel.elf
os-user: $(OSB)/userland.elf
os-iso: $(OSB)/sprintos.iso
os-run: $(OSB)/sprintos.iso
	qemu-system-x86_64 -m 256 -cdrom $< -serial stdio
os-test: $(OSB)/sprintos-test.iso $(OSB)/sprintos.iso
	python3 os/tests/qemu_test.py $(OSB)/sprintos-test.iso $(OSB)/sprintos.iso

os-img: $(OSB)/sprintos.img
os-img-run: $(OSB)/sprintos.img
	qemu-system-x86_64 -m 256 -drive format=raw,file=$< -serial stdio
# the same checks as os-test, but booted by the Sprint bootloader from a disk image
os-img-test: $(OSB)/sprintos-test.img $(OSB)/sprintos.img
	python3 os/tests/qemu_test.py $(OSB)/sprintos-test.img $(OSB)/sprintos.img

$(OSB)/sprintos-fstest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=fstest"

$(OSB)/sprintos-gputest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=gputest"

$(OSB)/sprintos-lxone.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=lxone"

# guard pages and PROT_NONE reservations (what a JVM rests on)
os-guard-test: $(OSB)/sprintos-lxone.img $(BUILD)/sprint
	python3 os/tests/guard_test.py $(OSB)/sprintos-lxone.img

$(OSB)/sprintos-jvmtest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=jvmtest"

# a Java virtual machine (OpenJDK, java.base) on the Linux layer
os-jvm-test: $(OSB)/sprintos-jvmtest.img $(BUILD)/sprint
	python3 os/tests/jvm_test.py $(OSB)/sprintos-jvmtest.img

$(OSB)/sprintos-usbtest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=usbtest"

# the USB stack (xHCI controller, enumeration, HID keyboard / mouse, mass storage) driven from ring 3 by usbd
os-usb-test: $(OSB)/sprintos-usbtest.img $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/usb_input_test.py $(OSB)/sprintos.img
	for c in qemu-xhci usb-ehci piix3-usb-uhci pci-ohci; do python3 os/tests/usb_test.py $(OSB)/sprintos-usbtest.img $$c || exit 1; done

$(OSB)/sprintos-audiotest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=audiotest"

$(OSB)/sprintos-mediatest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=mediatest"

# the `media` module (FFmpeg inside the user processes) decodes a video + audio file from the disk; the host's ffmpeg is the reference
os-media-test: $(OSB)/sprintos-mediatest.img $(BUILD)/sprint
	python3 os/tests/media_test.py $(OSB)/sprintos-mediatest.img

# an AC'97 sound card: the audiod server plays a 440 Hz and an 880 Hz tone from ring 3; QEMU's wav backend writes what the card played
os-audio-test: $(OSB)/sprintos-audiotest.img $(BUILD)/sprint
	python3 os/tests/audio_test.py $(OSB)/sprintos-audiotest.img

# the desktop through the GPU: VirGL on QEMU's virtio-vga-gl (needs Xvfb; the host renders with llvmpipe)
os-gpu3d-test: $(OSB)/sprintos-gputest.img $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/gpu3d_test.py $(OSB)/sprintos-gputest.img $(OSB)/sprintos.img

# a VirtIO-GPU (virtio-vga): the gpud server drives it from ring 3; QEMU's screendump shows what it displayed
os-gpu-test: $(OSB)/sprintos-gputest.img $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/gpu_test.py $(OSB)/sprintos-gputest.img $(OSB)/sprintos.img

# the desktop follows the host display's size (QEMU VNC: SetDesktopSize -> virtio-gpu display event -> gpud makes the screen again -> guid)
os-gpu-resize-test: $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/gpu_resize_test.py $(OSB)/sprintos.img

# the same on the VirGL path (QEMU gtk window on Xvfb, resized with xdotool)
os-gpu3d-resize-test: $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/gpu3d_resize_test.py $(OSB)/sprintos.img

# the desktop's menus and settings (right click, Start menu, Settings kept as JSON on the disk)
os-gui-test: $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/gui_test.py $(OSB)/sprintos.img
	python3 os/tests/pointer2_test.py $(OSB)/sprintos.img
	python3 os/tests/media_gui_test.py $(OSB)/sprintos.img

# interactive Linux programs (less, nano, vi) in the Shell window: the terminal emulator on whole-screen programs
os-tty-test: $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/tty_test.py $(OSB)/sprintos.img

$(OSB)/sprintos-nettest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=nettest"

# an Intel E1000 / E1000E: the netd server drives it from ring 3 with interrupts; it gets an ARP reply from QEMU's user-mode gateway
os-net-test: $(OSB)/sprintos-nettest.img $(BUILD)/sprint
	python3 os/tests/net_test.py $(OSB)/sprintos-nettest.img

# the JIT inside the kernel's own Sprint VM: with and without it (kernel command line `kbench` / `nojit`)
os-jit-test: $(OSB)/kernel.elf $(BUILD)/sprint
	python3 os/tests/jit_test.py $(OSB)

# does the kernel's own work run in parallel? (system-call-heavy processes on 1, 2 and 4 CPUs)
# how much the kernel's shared locks cost: counters of every lock while 4 workers allocate and free pages (a measurement, no pass / fail)
os-lockbench: $(OSB)/kernel.elf $(BUILD)/sprint
	python3 os/tests/lockbench.py $(OSB)

os-smp-test: $(OSB)/kernel.elf $(BUILD)/sprint
	python3 os/tests/smp_test.py $(OSB)

# a second ATA disk formatted with SprintFS: the Sprint kernel mounts it, reads and writes it
os-disk-test: $(OSB)/sprintos-fstest.img $(BUILD)/sprint
	python3 os/tests/disk_test.py $(OSB)/sprintos-fstest.img

os-hybrid: $(OSB)/sprintos-hybrid.img
os-hybrid-run: $(OSB)/sprintos-hybrid.img
	qemu-system-x86_64 -m 256 -drive format=raw,file=$< -serial stdio
os-hybrid-uefi-run: $(OSB)/sprintos-hybrid.img
	qemu-system-x86_64 -m 256 -bios $(OVMF) -drive format=raw,file=$< -serial stdio
# the same image, the same checks: once booted by the BIOS (SeaBIOS), once by UEFI (OVMF)
os-hybrid-test: $(OSB)/sprintos-hybrid-test.img $(OSB)/sprintos-hybrid.img
	@echo "== BIOS"; python3 os/tests/qemu_test.py $(OSB)/sprintos-hybrid-test.img $(OSB)/sprintos-hybrid.img
	@echo "== UEFI"; SPRINT_FIRMWARE=uefi SPRINT_OVMF=$(OVMF) python3 os/tests/qemu_test.py $(OSB)/sprintos-hybrid-test.img $(OSB)/sprintos-hybrid.img

os-uefi: $(OSB)/sprintos-uefi.img
# OVMF (apt install ovmf) is the UEFI firmware for QEMU
OVMF ?= $(firstword $(wildcard /usr/share/ovmf/OVMF.fd /usr/share/OVMF/OVMF.fd /usr/share/qemu/OVMF.fd))
os-uefi-run: $(OSB)/sprintos-uefi.img
	qemu-system-x86_64 -m 256 -bios $(OVMF) -drive format=raw,file=$< -serial stdio
os-uefi-test: $(OSB)/sprintos-uefi-test.img $(OSB)/sprintos-uefi.img
	SPRINT_OVMF=$(OVMF) python3 os/tests/qemu_test.py $(OSB)/sprintos-uefi-test.img $(OSB)/sprintos-uefi.img

# Secure Boot (needs qemu, the OVMF firmware with Secure Boot, openssl, virt-fw-vars (pip install virt-firmware) and sbverify (sbsigntool)):
# the loader is signed by the Sprint signer, enforced by the firmware; see os/tests/secureboot_test.py
os-secureboot-test: $(OSB)/kernel.elf $(UEFI_SP) $(BUILD)/sprint
	python3 os/tests/secureboot_test.py
# a signed hybrid image with throw-away keys (TEST KEYS ONLY: generate your own for real use):  make os-secureboot-image
os-secureboot-image: $(OSB)/kernel.elf $(HYBRID_SP) $(BUILD)/sprint
	@mkdir -p $(OSB)/keys
	@[ -f $(OSB)/keys/sprintos.key ] || openssl req -new -x509 -newkey rsa:2048 -nodes -keyout $(OSB)/keys/sprintos.key -out $(OSB)/keys/sprintos.crt -days 3650 -subj "/CN=Sprint OS test signing key/" -sha256
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/hybridboot.sp $(OSB)/kernel32.elf $(OSB)/sprintos-hybrid-signed.img '$(OS_MENU)' $(OSB)/kernel.elf $(OSB)/keys/sprintos.key $(OSB)/keys/sprintos.crt
.PHONY: os-secureboot-test os-secureboot-image

# the boot menu of the BIOS loader, the UEFI loader and the hybrid image (keys sent to the menu through the QEMU monitor)
os-menu-test: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp $(UEFI_SP) $(HYBRID_SP) $(BUILD)/sprint
	python3 os/tests/menu_test.py
.PHONY: os-menu-test

$(OSB)/sprintos-exptest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=exptest"

# the file manager: its logic on the real file system server (copy, cut, paste, rename, delete, a binary file), the host checks the disk afterwards; and the desktop's
# Explorer icon opens its window through guid
os-explorer-test: $(OSB)/sprintos-exptest.img $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/explorer_test.py $(OSB)/sprintos-exptest.img $(OSB)/sprintos.img

$(OSB)/sprintos-lxtest.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=lxtest"

# Linux programs (static-pie, built here with musl-gcc) run on SprintOS: the kernel forwards their system calls to linuxd, which answers them in Sprint
# the lock screen and the AI chat (mock API server on the host; QEMU without display)
os-ai-test: $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/ai_lock_test.py $(OSB)/sprintos.img

# GCC 14 (the store pack with static-PIE cc1/driver, tools/linux/build_gcc_pie.sh) compiles and runs C and C++ programs (skipped without the pack and the build)
os-gcc-test: $(OSB)/sprintos-lxrun.img $(BUILD)/sprint
	python3 os/tests/gcc_test.py $(OSB)/sprintos-lxrun.img

os-linux-test: $(OSB)/sprintos-lxtest.img $(BUILD)/sprint
	python3 os/tests/linux_test.py $(OSB)/sprintos-lxtest.img

$(OSB)/sprintos-lxrun.img: $(OSB)/kernel.elf os/boot/sprintboot.sp os/boot/bios_loader.sp os/boot/elf32.sp os/boot/boot_menu.sp stdlib/asm.sp $(BUILD)/sprint
	$(BUILD)/sprint run --allow-read=$(OSB) --allow-write=$(OSB) os/boot/sprintboot.sp $(OSB)/kernel32.elf $@ "init=lxrun"

# the DRM render node (virtio_gpu) for Linux programs: raw virtgpu ioctls and a GPU clear (QEMU virtio-vga-gl on Xvfb)
os-drm-test: $(OSB)/sprintos-lxrun.img $(BUILD)/sprint
	python3 os/tests/drm_test.py $(OSB)/sprintos-lxrun.img

# Mesa's EGL/GBM/GLES (the host distribution's, with LLVM) on the DRM render node
os-egl-test: $(OSB)/sprintos-lxrun.img $(BUILD)/sprint
	python3 os/tests/egl_test.py $(OSB)/sprintos-lxrun.img

# mc-classic-c on the GPU (needs a clone of github.com/degradka/mc-classic-c at $MC_SRC/.. and the Mesa disk of os-egl-test)
os-mc-gpu-test: $(OSB)/sprintos-lxrun.img $(BUILD)/sprint
	python3 os/tests/mc_gpu_test.py $(OSB)/sprintos-lxrun.img

# mc-classic-c in a desktop window with keyboard and mouse (the disk of os-egl-test, the clone of mc-classic-c)
os-mc-gui-test: $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/mc_gui_test.py $(OSB)/sprintos.img

# the video player's picture as a GPU layer (QEMU virtio-vga-gl on Xvfb; needs ffmpeg on the host to make the clip)
os-video-gpu-test: $(OSB)/sprintos.img $(BUILD)/sprint
	python3 os/tests/video_gpu_test.py $(OSB)/sprintos.img
