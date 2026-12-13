; ===========================================================================
; VGAEDGE.COM - check that mode 12h (640x480x16) shows exactly lines 0..479
; nasm -f bin vgaedge.asm -o VGAEDGE.COM
;
; Line 0 red, line 479 green, a white frame inside them, and lines 480..511
; (video memory past the screen, never meant to be seen) yellow.
; Correct: red on top, green at the bottom, no yellow anywhere.
; Any key returns to text mode.
; ===========================================================================
[BITS 16]
[CPU 186]
[ORG 100h]

    mov ax, 0012h
    int 10h
    push 0A000h
    pop es
    cld
    mov dx, 3CEh                ; graphics controller: write mode 0,
    mov ax, 0005h               ; no set/reset, no rotate, bit mask FFh
    out dx, ax
    mov ax, 0001h
    out dx, ax
    mov ax, 0003h
    out dx, ax
    mov ax, 0FF08h
    out dx, ax

    mov bx, 480                 ; lines 480..511: yellow (14)
    mov cx, 32
    mov al, 14
    call fill_lines
    mov bx, 0                   ; line 0: red (4)
    mov cx, 1
    mov al, 4
    call fill_lines
    mov bx, 479                 ; line 479: green (2)
    mov cx, 1
    mov al, 2
    call fill_lines
    mov bx, 1                   ; lines 1 and 478: white (15)
    mov cx, 1
    mov al, 15
    call fill_lines
    mov bx, 478
    mov cx, 1
    mov al, 15
    call fill_lines

    xor ax, ax
    int 16h
    mov ax, 0003h
    int 10h
    mov ax, 4C00h
    int 21h

; BX = first line, CX = lines, AL = colour: the lines are cleared in all
; planes, then FFh is written to the planes of the colour
fill_lines:
    pusha
    push ax                     ; colour
    mov ax, 80
    mul bx
    mov di, ax                  ; DI = first line * 80
    mov ax, 40
    mul cx
    mov si, ax                  ; SI = words to write (40 per line)
    mov dx, 3C4h                ; sequencer map mask
    mov ax, 0F02h               ; all planes
    out dx, ax
    mov cx, si
    push di
    xor ax, ax
    rep stosw
    pop di
    pop ax
    mov ah, al                  ; map mask = colour planes
    mov al, 02h
    out dx, ax
    mov cx, si
    mov ax, 0FFFFh
    rep stosw
    popa
    ret
