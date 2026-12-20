ENTRY(nuplayer_spat)
SECTIONS
{
    . = 0x7d800;
    .text : { *(.text) }
    /DISCARD/ : { *(.comment) *(.note .note.*) *(.data .bss) }
}
property_get_int32 = 0x17d830;
