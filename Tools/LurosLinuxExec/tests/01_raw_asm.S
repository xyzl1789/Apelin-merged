.text
.global _start
_start:
    /* write(1, msg, msg_len) -> nr 64 */
    mov x0, #1
    adrp x1, msg
    add x1, x1, :lo12:msg
    mov x2, #32
    mov x8, #64
    svc #0

    /* exit_group(42) -> nr 94 */
    mov x0, #42
    mov x8, #94
    svc #0

.section .rodata
msg:
    .ascii "Hello from raw ARM64 Linux ELF!\n"
