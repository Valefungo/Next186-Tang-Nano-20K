; ===========================================================================
; KBXLAT.COM - switch the Next186 8042 scancode translation (src/KB_8042.v)
; nasm -f bin kbxlat.asm -o KBXLAT.COM
;
;   KBXLAT 1   keyboard bytes translated to Set 1 (Windows 3.0, games that
;              read port 60h themselves)
;   KBXLAT 0   native Set 2 again, what the Next186 BIOS expects
;
; Only sends command 90h / 91h to port 64h; nothing else is touched.
; ===========================================================================
[BITS 16]
[CPU 186]
[ORG 100h]

start:
    mov si, 81h
.scan:
    lodsb
    cmp al, 0Dh
    je usage
    cmp al, '1'
    je .on
    cmp al, '0'
    jne .scan
    mov bl, 91h
    jmp short send
.on:
    mov bl, 90h
send:
    xor cx, cx
.wait:
    in al, 64h                  ; input buffer empty?
    test al, 2
    loopnz .wait
    mov al, bl
    out 64h, al
    mov ax, 4C00h
    int 21h

usage:
    mov dx, msg_usage
    mov ah, 9
    int 21h
    mov ax, 4C01h
    int 21h

msg_usage db 'KBXLAT 1 = Set 1 scancodes (Windows), KBXLAT 0 = Set 2 (BIOS)', 0Dh, 0Ah, '$'
