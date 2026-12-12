; ===========================================================================
; EMS4TEST.ASM - functional test of the LIM EMS 4.0 calls of NEXTEMS.SYS
; nasm -f bin ems4test.asm -o EMS4TEST.COM
;
; Needs all expanded memory free (run it from the DOS prompt, not from
; Windows). Prints one line per test and "ALL PASSED" or the failure count.
; ===========================================================================
[BITS 16]
[CPU 186]
[ORG 100h]

%macro TEST 1
    mov byte [tnum], %1
%endmacro
; EMM call that must succeed
%macro EMMOK 0
    int 67h
    call expect_ok
%endmacro
; EMM call that must fail with code %1
%macro EMMERR 1
    int 67h
    mov bl, %1
    call expect_err
%endmacro

start:
    mov dx, msg_title
    call puts
    ; keep 64KB for the program, get two 64KB buffers
    mov ah, 4Ah
    mov bx, 1000h
    int 21h
    mov ah, 48h
    mov bx, 1000h
    int 21h
    jc no_mem
    mov [buf1], ax
    mov ah, 48h
    mov bx, 1000h
    int 21h
    jc no_mem
    mov [buf2], ax

    ; EMM present? (INT 67h vector segment:000Ah = "EMMXXXX0")
    mov ax, 3567h
    int 21h
    mov di, 0Ah
    mov si, emm_name
    mov cx, 8
    repe cmpsb
    push cs
    pop es
    je have_emm
    mov dx, msg_noemm
    call puts
    mov ax, 4C02h
    int 21h
no_mem:
    mov dx, msg_nomem
    call puts
    mov ax, 4C03h
    int 21h

have_emm:
; --- 1: status, version, frame
    TEST 1
    mov ah, 40h
    EMMOK
    mov ah, 46h
    EMMOK
    cmp al, 40h
    call expect_eq
    mov ah, 41h
    EMMOK
    cmp bx, 0E000h
    call expect_eq
    call done_test

; --- 2: page counts, all free
    TEST 2
    mov ah, 42h
    EMMOK
    mov [total], dx
    mov [free0], bx
    cmp bx, dx
    call expect_eq
    cmp dx, 440
    call expect_eq
    call done_test

; --- 3: allocation errors
    TEST 3
    mov ah, 43h
    xor bx, bx
    EMMERR 89h
    mov ah, 43h
    mov bx, [total]
    inc bx
    EMMERR 87h
    call done_test

; --- 4: allocate A (100) and B (50), fill and verify every page
    TEST 4
    mov ah, 43h
    mov bx, 100
    EMMOK
    mov [hA], dx
    mov ah, 43h
    mov bx, 50
    EMMOK
    mov [hB], dx
    mov ah, 42h
    EMMOK
    mov ax, [free0]
    sub ax, 150
    cmp bx, ax
    call expect_eq
    mov dx, [hA]
    xor bx, bx
    mov cx, 100
    call fill_pages
    mov dx, [hB]
    xor bx, bx
    mov cx, 50
    call fill_pages
    mov dx, [hA]
    xor bx, bx
    mov cx, 100
    call check_pages
    mov dx, [hB]
    xor bx, bx
    mov cx, 50
    call check_pages
    call done_test

; --- 5: grow A to 150 (B's table entries move), old data intact
    TEST 5
    mov ah, 51h
    mov dx, [hA]
    mov bx, 150
    EMMOK
    cmp bx, 150
    call expect_eq
    mov dx, [hA]
    xor bx, bx
    mov cx, 100
    call check_pages
    mov dx, [hB]
    xor bx, bx
    mov cx, 50
    call check_pages
    mov dx, [hA]
    mov bx, 100
    mov cx, 50
    call fill_pages
    mov dx, [hA]
    xor bx, bx
    mov cx, 150
    call check_pages
    call done_test

; --- 6: shrink A to 30, counts and data
    TEST 6
    mov ah, 51h
    mov dx, [hA]
    mov bx, 30
    EMMOK
    mov ah, 4Ch
    mov dx, [hA]
    EMMOK
    cmp bx, 30
    call expect_eq
    mov ah, 42h
    EMMOK
    mov ax, [free0]
    sub ax, 80
    cmp bx, ax
    call expect_eq
    mov dx, [hA]
    xor bx, bx
    mov cx, 30
    call check_pages
    mov dx, [hB]
    xor bx, bx
    mov cx, 50
    call check_pages
    mov ax, 4400h
    mov dx, [hA]
    mov bx, 30                  ; past the end now
    EMMERR 8Ah
    call done_test

; --- 7: handle count and handle/pages list
    TEST 7
    mov ah, 4Bh
    EMMOK
    cmp bx, 3                   ; OS handle 0, A, B
    call expect_eq
    mov ah, 4Dh
    mov di, tbuf
    EMMOK
    cmp bx, 3
    call expect_eq
    mov ax, [hB]
    cmp [tbuf + 8], ax
    call expect_eq
    cmp word [tbuf + 10], 50
    call expect_eq
    call done_test

; --- 8: map multiple pages, by slot and by segment
    TEST 8
    mov ax, 5000h
    mov dx, [hA]
    mov cx, 4
    mov si, mm_slots
    EMMOK
    mov dx, [hA]
    mov si, 3
    mov ax, 0E000h
    call check_window           ; slot 0 = A page 3
    mov si, 0
    mov ax, 0EC00h
    call check_window           ; slot 3 = A page 0
    mov ax, 5001h
    mov dx, [hB]
    mov cx, 2
    mov si, mm_segs
    EMMOK
    mov dx, [hB]
    mov si, 7
    mov ax, 0E400h
    call check_window
    mov si, 9
    mov ax, 0E800h
    call check_window
    mov ax, 5001h
    mov dx, [hB]
    mov cx, 1
    mov si, mm_badseg
    EMMERR 8Bh
    call done_test

; --- 9: full page map save/restore (4Eh)
    TEST 9
    mov ax, 4E03h
    EMMOK
    cmp al, 8
    call expect_eq
    mov ax, 4E00h
    mov di, mapbuf
    EMMOK
    mov ax, 4400h               ; disturb slot 0
    mov dx, [hB]
    mov bx, 20
    EMMOK
    mov ax, 4E01h
    mov si, mapbuf
    EMMOK
    mov dx, [hA]
    mov si, 3
    mov ax, 0E000h
    call check_window
    call done_test

; --- 10: partial page map (4Fh)
    TEST 10
    mov ax, 4F02h
    mov bx, 2
    EMMOK
    cmp al, 10
    call expect_eq
    mov ax, 4F00h
    mov si, pm_list
    mov di, pmbuf
    EMMOK
    mov ax, 4400h               ; slot 0 <- B 1
    mov dx, [hB]
    mov bx, 1
    EMMOK
    mov ax, 4402h               ; slot 2 <- B 2
    mov dx, [hB]
    mov bx, 2
    EMMOK
    mov ax, 4F01h
    mov si, pmbuf
    EMMOK
    mov dx, [hA]
    mov si, 3
    mov ax, 0E000h
    call check_window
    mov dx, [hB]
    mov si, 9
    mov ax, 0E800h
    call check_window
    call done_test

; --- 11: per-handle save/restore (47h/48h)
    TEST 11
    mov ah, 48h
    mov dx, [hA]
    EMMERR 8Eh
    mov ah, 47h
    mov dx, [hA]
    EMMOK
    mov ah, 47h
    mov dx, [hA]
    EMMERR 8Dh
    mov ax, 4400h
    mov dx, [hB]
    mov bx, 5
    EMMOK
    mov ah, 48h
    mov dx, [hA]
    EMMOK
    mov dx, [hA]
    mov si, 3
    mov ax, 0E000h
    call check_window
    call done_test

; --- 12: unmap shows a page outside the pool
    TEST 12
    mov ax, 4400h
    mov dx, [hA]
    xor bx, bx
    EMMOK
    mov ax, 4400h
    mov bx, 0FFFFh
    EMMOK
    push es
    mov ax, 0E000h
    mov es, ax
    mov word [es:0], 1234h      ; scribble on the unmapped window
    pop es
    mov ax, 4400h
    mov dx, [hA]
    xor bx, bx
    EMMOK
    mov dx, [hA]
    xor si, si
    mov ax, 0E000h
    call check_window
    call done_test

; --- 13: handle names and directory
    TEST 13
    mov ax, 5301h
    mov dx, [hA]
    mov si, nameA
    EMMOK
    mov ax, 5301h
    mov dx, [hB]
    mov si, nameB
    EMMOK
    mov ax, 5301h
    mov dx, [hB]
    mov si, nameA
    EMMERR 0A1h
    mov ax, 5300h
    mov dx, [hB]
    mov di, tbuf
    EMMOK
    mov si, nameB
    mov di, tbuf
    mov cx, 8
    repe cmpsb
    call expect_eq
    mov ax, 5401h
    mov si, nameB
    EMMOK
    cmp dx, [hB]
    call expect_eq
    mov ax, 5401h
    mov si, nameX
    EMMERR 0A0h
    mov ax, 5402h
    EMMOK
    cmp bx, 64
    call expect_eq
    mov ax, 5400h
    mov di, tbuf
    EMMOK
    cmp al, 3
    call expect_eq
    call done_test

; --- 14: move conventional -> EMS -> conventional across pages (57h)
    TEST 14
    call fill_buf1
    mov word [mv_len], 40000
    mov word [mv_len+2], 0
    mov byte [mv_st], 0
    mov word [mv_sh], 0
    mov word [mv_so], 0
    mov ax, [buf1]
    mov [mv_ss], ax
    mov byte [mv_dt], 1
    mov ax, [hB]
    mov [mv_dh], ax
    mov word [mv_do], 1000h
    mov word [mv_ds], 2
    mov ax, 5700h
    mov si, mv_desc
    EMMOK
    call clear_buf2
    call swap_desc
    mov ax, 5700h
    mov si, mv_desc
    EMMOK
    mov cx, 40000
    call compare_bufs
    call done_test

; --- 15: exchange EMS <-> EMS (A pages 0-1 with B pages 10-11)
    TEST 15
    mov word [mv_len], 32768
    mov word [mv_len+2], 0
    mov byte [mv_st], 1
    mov ax, [hA]
    mov [mv_sh], ax
    mov word [mv_so], 0
    mov word [mv_ss], 0
    mov byte [mv_dt], 1
    mov ax, [hB]
    mov [mv_dh], ax
    mov word [mv_do], 0
    mov word [mv_ds], 10
    mov ax, 5701h
    mov si, mv_desc
    EMMOK
    ; A page 0 now holds B page 10's pattern, and so on
    mov ax, 4400h
    mov dx, [hA]
    xor bx, bx
    EMMOK
    mov ax, [hB]
    mov bx, 10
    call pattern
    mov [want], ax
    mov ax, 0E000h
    call check_window_w
    mov ax, 4400h
    mov dx, [hB]
    mov bx, 11
    EMMOK
    mov ax, [hA]
    mov bx, 1
    call pattern
    mov [want], ax
    mov ax, 0E000h
    call check_window_w
    call done_test

; --- 16: overlapping move inside one handle (status 92h)
    TEST 16
    mov word [mv_len], 30300
    mov word [mv_len+2], 0
    mov byte [mv_st], 0
    mov word [mv_sh], 0
    mov word [mv_so], 0
    mov ax, [buf1]
    mov [mv_ss], ax
    mov byte [mv_dt], 1
    mov ax, [hB]
    mov [mv_dh], ax
    mov word [mv_do], 0
    mov word [mv_ds], 20
    mov ax, 5700h
    mov si, mv_desc
    EMMOK
    ; B 20:0000 len 30000 -> B 20:012C (300 bytes up)
    mov word [mv_len], 30000
    mov byte [mv_st], 1
    mov ax, [hB]
    mov [mv_sh], ax
    mov word [mv_ss], 20
    mov word [mv_do], 300
    mov ax, 5700h
    mov si, mv_desc
    EMMERR 92h
    ; back to buf2 and compare: first 300 bytes unchanged, rest shifted
    mov word [mv_len], 30300
    mov byte [mv_dt], 0
    mov word [mv_dh], 0
    mov word [mv_do], 0
    mov ax, [buf2]
    mov [mv_ds], ax
    mov word [mv_so], 0
    call clear_buf2
    mov ax, 5700h
    mov si, mv_desc
    EMMOK
    push ds
    mov ds, [buf2]
    xor si, si
    xor cx, cx
    xor bx, bx
.ov:
    mov ax, bx
    cmp bx, 300
    jb .ov1
    sub ax, 300
.ov1:
    mov dl, 7
    mul dl
    add al, 3
    cmp al, [si]
    jne .ovbad
    inc si
    inc bx
    cmp bx, 30300
    jb .ov
    pop ds
    jmp short .ovok
.ovbad:
    pop ds
    call fail
.ovok:
    call done_test

; --- 17: hardware info, mappable array, raw allocation, alternate map
    TEST 17
    mov ax, 5801h
    EMMOK
    cmp cx, 4
    call expect_eq
    mov ax, 5800h
    mov di, tbuf
    EMMOK
    cmp word [tbuf + 12], 0EC00h
    call expect_eq
    cmp word [tbuf + 14], 3
    call expect_eq
    mov ax, 5901h
    EMMOK
    cmp dx, [total]
    call expect_eq
    mov ax, 5A00h               ; zero pages allowed here
    xor bx, bx
    EMMOK
    mov [hC], dx
    mov ah, 51h
    mov dx, [hC]
    mov bx, 5
    EMMOK
    mov dx, [hC]
    xor bx, bx
    mov cx, 5
    call fill_pages
    mov dx, [hB]
    xor bx, bx
    mov cx, 2
    call check_pages
    mov ah, 45h
    mov dx, [hC]
    EMMOK
    mov ax, 5B02h
    EMMOK
    cmp dx, 8
    call expect_eq
    mov ax, 5B01h
    xor bl, bl
    mov di, mapbuf
    EMMOK
    mov ax, 5B00h
    EMMOK
    cmp di, mapbuf
    call expect_eq
    mov ax, 5B01h               ; back to no context area
    xor bl, bl
    xor di, di
    push es
    mov es, di
    int 67h
    pop es
    call expect_ok
    call done_test

; --- 18: 56h/55h, call and jump into code in expanded memory
    TEST 18
    mov [mc_newp+2], cs         ; far pointers of the descriptors
    mov [mc_oldp+2], cs
    mov [mcb_newp+2], cs
    mov [mcb_oldp+2], cs
    mov [mj_listp+2], cs
    mov [mjb_listp+2], cs
    mov ah, 43h
    mov bx, 2
    EMMOK
    mov [hD], dx
    mov ax, 4400h               ; page 0 = code
    xor bx, bx
    EMMOK
    push es
    push 0E000h
    pop es
    xor di, di
    mov si, ems_code
    mov cx, ems_code_len
    rep movsb
    mov [es:ems_jseg], cs
    pop es
    mov ax, 4400h               ; page 1 = marker
    mov bx, 1
    mov dx, [hD]
    EMMOK
    push es
    push 0E000h
    pop es
    mov word [es:0], 0BEEFh
    pop es
    mov ax, 5602h
    EMMOK
    cmp bx, 30
    call expect_eq
    ; call E400:0000 with page 0 in slot 1; on return page 1 goes there
    mov [save_sp], sp
    mov ax, 5600h
    mov dx, [hD]
    mov cx, 5A5Ah
    mov si, mc_struct
    mov di, 2222h
    xor bx, bx
    int 67h
    call expect_ok
    cmp sp, [save_sp]
    call expect_eq
    cmp bx, 0A5A5h              ; the code ran (BX = NOT CX)
    call expect_eq
    cmp di, 2222h
    call expect_eq
    cmp si, mc_struct
    call expect_eq
    mov ax, 0E400h
    mov word [want], 0BEEFh
    push es
    mov es, ax
    cmp word [es:0], 0BEEFh
    pop es
    call expect_eq
    ; invalid old list: error, nothing called
    mov ax, 5600h
    mov dx, [hD]
    mov cx, 5A5Ah
    mov si, mcb_struct
    xor bx, bx
    int 67h
    test bx, bx
    call expect_eq
    mov bl, 8Ah
    call expect_err
    mov ax, 5603h
    EMMERR 8Fh
    ; too many entries
    mov ax, 5501h
    mov dx, [hD]
    mov si, mjb_struct
    EMMERR 8Bh
    ; jump to E800:0010 with page 0 at segment E800h; it jumps to back55
    mov [save_sp], sp
    mov ax, 5501h
    mov dx, [hD]
    mov cx, 1234h
    mov si, mj_struct
    int 67h
    call fail                   ; only reached on error
    jmp short after55
back55:
    call expect_ok
    cmp bx, 0EDCBh
    call expect_eq
    cmp sp, [save_sp]
    call expect_eq
after55:
    mov ah, 45h
    mov dx, [hD]
    EMMOK
    call done_test

; --- 19: release everything; INT 15h AH=88h hides extended memory
    TEST 19
    mov ah, 45h
    mov dx, [hA]
    EMMOK
    mov ah, 45h
    mov dx, [hB]
    EMMOK
    mov ah, 45h
    mov dx, [hB]
    EMMERR 83h
    mov ah, 42h
    EMMOK
    cmp bx, [free0]
    call expect_eq
    mov ah, 88h
    int 15h
    test ax, ax
    call expect_eq
    call done_test

    ; summary
    cmp word [nfail], 0
    jne .some
    mov dx, msg_all
    call puts
    mov ax, 4C00h
    int 21h
.some:
    mov ax, [nfail]
    call prhex
    mov dx, msg_failed
    call puts
    mov ax, 4C01h
    int 21h

; ---------------------------------------------------------------------------
; helpers
; ---------------------------------------------------------------------------

; AX = handle, BX = page -> AX = fill word for that page
pattern:
    shl ax, 10
    add ax, bx
    xor ax, 5A00h
    ret

; DX = handle, BX = first page, CX = count: fill pages via slot 1
fill_pages:
    pusha
.l: push cx
    push bx
    push dx
    mov ax, 4401h
    int 67h
    call expect_ok
    pop dx
    pop bx
    mov ax, dx
    push bx
    call pattern
    pop bx
    push es
    push 0E400h
    pop es
    xor di, di
    mov cx, 2000h
    rep stosw
    pop es
    inc bx
    pop cx
    loop .l
    popa
    ret

; DX = handle, BX = first page, CX = count: verify pages via slot 3
check_pages:
    pusha
.l: push cx
    push bx
    push dx
    mov ax, 4403h
    int 67h
    call expect_ok
    pop dx
    pop bx
    mov ax, dx
    push bx
    call pattern
    pop bx
    push es
    push 0EC00h
    pop es
    xor di, di
    mov cx, 2000h
    repe scasw
    pop es
    je .ok
    call fail
.ok:
    inc bx
    pop cx
    loop .l
    popa
    ret

; window AX (segment) must hold the pattern of handle DX, page SI
check_window:
    pusha
    push ax
    mov ax, dx
    mov bx, si
    call pattern
    mov [want], ax
    pop ax
    popa
    ; fall through
; window AX must be filled with the word [want]
check_window_w:
    pusha
    push es
    mov es, ax
    xor di, di
    mov ax, [want]
    mov cx, 2000h
    repe scasw
    pop es
    je .ok
    call fail
.ok:
    popa
    ret

fill_buf1:
    pusha
    push es
    mov es, [buf1]
    xor di, di
    xor bx, bx
.l: mov al, bl
    mov dl, 7
    mul dl
    add al, 3
    stosb
    inc bx
    cmp bx, 0FFFFh
    jne .l
    pop es
    popa
    ret

clear_buf2:
    pusha
    push es
    mov es, [buf2]
    xor di, di
    mov cx, 8000h
    mov ax, 0EEEEh
    rep stosw
    pop es
    popa
    ret

; CX bytes of buf1 and buf2 must match
compare_bufs:
    pusha
    push ds
    push es
    mov es, [buf2]
    mov ds, [buf1]
    xor si, si
    xor di, di
    repe cmpsb
    pop es
    pop ds
    je .ok
    call fail
.ok:
    popa
    ret

; descriptor: exchange source and destination, destination = buf2
swap_desc:
    mov al, [mv_dt]
    mov [mv_st], al
    mov ax, [mv_dh]
    mov [mv_sh], ax
    mov ax, [mv_do]
    mov [mv_so], ax
    mov ax, [mv_ds]
    mov [mv_ss], ax
    mov byte [mv_dt], 0
    mov word [mv_dh], 0
    mov word [mv_do], 0
    mov ax, [buf2]
    mov [mv_ds], ax
    ret

expect_ok:
    test ah, ah
    jz .ok
    call fail
.ok:
    ret

; AH must equal BL
expect_err:
    cmp ah, bl
    je .ok
    call fail
.ok:
    ret

; ZF must be set
expect_eq:
    je .ok
    call fail
.ok:
    ret

; record a failure of the current test, show AX
fail:
    pushf
    pusha
    inc word [nfail]
    inc byte [tfail]
    cmp byte [tfail], 1
    jne .quiet
    push ax
    mov dx, msg_fail
    call puts
    mov al, [tnum]
    xor ah, ah
    call prdec
    mov dx, msg_ax
    call puts
    pop ax
    call prhex
    mov dx, msg_crlf
    call puts
.quiet:
    popa
    popf
    ret

done_test:
    cmp byte [tfail], 0
    jne .bad
    mov dx, msg_test
    call puts
    mov al, [tnum]
    xor ah, ah
    call prdec
    mov dx, msg_ok
    call puts
.bad:
    mov byte [tfail], 0
    ret

puts:
    push ax
    mov ah, 9
    int 21h
    pop ax
    ret

prhex:
    pusha
    mov cx, 4
.l: rol ax, 4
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
    loop .l
    popa
    ret

prdec:
    pusha
    mov bl, 10
    div bl
    push ax
    add al, '0'
    mov dl, al
    mov ah, 2
    int 21h
    pop ax
    mov dl, ah
    add dl, '0'
    mov ah, 2
    int 21h
    popa
    ret

; ---------------------------------------------------------------------------
msg_title   db 'EMS4TEST - LIM EMS 4.0 functions', 0Dh, 0Ah, '$'
msg_noemm   db 'No EMM installed', 0Dh, 0Ah, '$'
msg_nomem   db 'Not enough conventional memory', 0Dh, 0Ah, '$'
msg_test    db 'test $'
msg_ok      db ' ok', 0Dh, 0Ah, '$'
msg_fail    db 'test $'
msg_ax      db ' FAILED, AX=$'
msg_crlf    db 0Dh, 0Ah, '$'
msg_all     db 'ALL PASSED', 0Dh, 0Ah, '$'
msg_failed  db 'h failures', 0Dh, 0Ah, '$'
emm_name    db 'EMMXXXX0'
nameA       db 'TESTNAMA'
nameB       db 'TESTNAMB'
nameX       db 'NOSUCHNM'
mm_slots    dw 3, 0, 2, 1, 1, 2, 0, 3       ; (logical, slot) pairs
mm_segs     dw 7, 0E400h, 9, 0E800h
mm_badseg   dw 1, 0D000h
pm_list     dw 2, 0E000h, 0E800h

; code copied to EMS page 0: +0 called by 56h, +10h reached by 55h
ems_code:
    mov bx, cx
    not bx
    retf
    times 10h - ($ - ems_code) db 90h
    mov bx, cx
    not bx
    db 0EAh                     ; jmp far back55
    dw back55
ems_jseg    equ $ - ems_code
    dw 0
ems_code_len equ $ - ems_code

; 56h descriptors: target, new count, new list, old count, old list, reserved
mc_struct   dw 0, 0E400h
            db 1
mc_newp     dw mc_new, 0
            db 1
mc_oldp     dw mc_old, 0
            dw 0, 0, 0, 0
mcb_struct  dw 0, 0E400h
            db 1
mcb_newp    dw mc_new, 0
            db 1
mcb_oldp    dw mc_oldbad, 0
            dw 0, 0, 0, 0
mc_new      dw 0, 1                         ; page 0 -> slot 1
mc_old      dw 1, 1                         ; page 1 -> slot 1
mc_oldbad   dw 99, 1
; 55h descriptors: target, count, list
mj_struct   dw 10h, 0E800h
            db 1
mj_listp    dw mj_list, 0
mjb_struct  dw 10h, 0E800h
            db 5
mjb_listp   dw mj_list, 0
mj_list     dw 0, 0E800h                    ; page 0 at segment E800h

mv_desc:
mv_len      dd 0
mv_st       db 0
mv_sh       dw 0
mv_so       dw 0
mv_ss       dw 0
mv_dt       db 0
mv_dh       dw 0
mv_do       dw 0
mv_ds       dw 0

tnum        db 0
tfail       db 0
nfail       dw 0
total       dw 0
free0       dw 0
hA          dw 0
hB          dw 0
hC          dw 0
hD          dw 0
save_sp     dw 0
want        dw 0
buf1        dw 0
buf2        dw 0
mapbuf      times 16 db 0
pmbuf       times 16 db 0
tbuf        times 1200 db 0
