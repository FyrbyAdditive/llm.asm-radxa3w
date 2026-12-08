# llm.asm-radxa3w: what U-Boot runs from this card. tools/mkcard.py wraps this
# file as boot.scr, the name U-Boot looks for.
#
# Not an extlinux.conf: Radxa's U-Boot 2017.09 hands a menu entry's initrd
# size on cut to nine characters, 0x265a90c for the model's 0x265a90c0, and
# the image then refuses the model as incomplete. Here the size is kept whole.
#
# The addresses are this U-Boot's own kernel_addr_r, ramdisk_addr_r,
# fdt_addr_r and pxefile_addr_r, written out so that another U-Boot's
# environment cannot put the model on top of the device tree.
#
# vdd_cpu: U-Boot leaves the cores at 1.000 V. Rockchip's table for the RK3566
# asks 1.025 V at the image's 1416 MHz for the slowest chips it sells, and
# less for the others; the regulator lines set the 1.025 V.

setenv bootargs threads=4
if load ${devtype} ${devnum}:${distro_bootpart} 0x00e00000 ${prefix}settings.txt; then env import -t -r 0x00e00000 ${filesize}; fi
echo llm.asm-radxa3w: reading the model, about a minute
if load ${devtype} ${devnum}:${distro_bootpart} 0x0a200000 ${prefix}model.asmbin; then
setenv llm_size ${filesize}
load ${devtype} ${devnum}:${distro_bootpart} 0x00280000 ${prefix}image.img
load ${devtype} ${devnum}:${distro_bootpart} 0x08300000 ${prefix}rk3566-radxa-zero-3w.dtb
regulator dev vdd_cpu
regulator value 1025000
booti 0x00280000 0x0a200000:${llm_size} 0x08300000
fi
