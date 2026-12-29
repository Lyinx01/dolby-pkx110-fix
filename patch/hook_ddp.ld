ENTRY(hook_entry)
SECTIONS
{
    . = 0x2c0200;
    .text : { *(.text.entry) *(.text .text.*) . = ALIGN(4); *(.rodata.str*) *(.rodata .rodata.*) . = ALIGN(4); }
    /* 第二个固定入口：DdpDynamicConfig 最大输出声道门限，单独输出 hook_ddp_chan.bin */
    . = 0x2c0c00;
    .text.chan : { *(.ddpchan) . = ALIGN(4); }
    /* 原库 .bss 扩展区里的状态结构：只占地址，不产生文件内容，也不进 .bin */
    . = 0x2cc0c0;
    .bss.ctx (NOLOAD) : { *(.bss.ctx) }
    /DISCARD/ : { *(.comment) *(.note .note.*) *(.eh_frame .eh_frame_hdr) *(.data .data.* .bss .bss.*) }
}
log_print = 0x2be170;
sys_prop_get = 0x2c0100;
orig_error = 0x2ad8a4;
