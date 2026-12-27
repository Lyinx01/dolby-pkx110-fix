ENTRY(hook_entry)
SECTIONS
{
    . = 0x2c0200;
    .text : { *(.text.entry) *(.text .text.*) . = ALIGN(4); *(.rodata.str*) *(.rodata .rodata.*) . = ALIGN(4); }
    /DISCARD/ : { *(.comment) *(.note .note.*) *(.eh_frame .eh_frame_hdr) *(.data .data.* .bss .bss.*) }
}
log_print = 0x2be170;
sys_prop_get = 0x2c0100;
orig_process = 0x2be3f0;
