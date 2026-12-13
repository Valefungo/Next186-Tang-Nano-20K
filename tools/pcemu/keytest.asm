; KEYTEST.COM - read keys with INT 16h AH=10h until Esc, print each AX
; in hex. Sets 0040:00F0 = 'KT' while waiting so the emulator knows when
; to start typing.
[BITS 16]
[CPU 186]
[ORG 100h]
    push 40h
    pop es
    mov word [es:0F0h], 'KT'
    mov di, buf
.l: mov ah, 10h
    int 16h
    mov [di], ax
    add di, 2
    cmp ax, 011Bh
    je .done
    cmp di, buf + 400
    jb .l
.done:
    mov word [es:0F0h], 0
    mov si, buf
.p: lodsw
    call prhex
    mov dl, ' '
    mov ah, 2
    int 21h
    cmp si, di
    jb .p
    mov dl, 13
    mov ah, 2
    int 21h
    mov dl, 10
    int 21h
    mov ax, 4C00h
    int 21h
prhex:
    mov cx, 4
.h: rol ax, 4
    push ax
    and al, 0Fh
    add al, '0'
    cmp al, '9'
    jbe .d
    add al, 7
.d: mov dl, al
    mov ah, 2
    int 21h
    pop ax
    loop .h
    ret
buf:
