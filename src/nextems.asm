; ===========================================================================
; NEXTEMS.ASM - LIM EMS 4.0 device driver for the Next186 SoC (src/ems_map.v)
; Pure 8086/80186 code.
;
; Assemble with NASM: nasm -f bin nextems.asm -o NEXTEMS.SYS
; CONFIG.SYS:         DEVICE=C:\NEXTEMS.SYS
;
; Hardware: four 16KB windows at E000h/E400h/E800h/EC00h, each mapped onto
; any 16KB page of the 8MB SDRAM through ports 260h/262h/264h/266h; port
; 268h enables the frame (reads 454Dh, "EM").
;
; Pool: SDRAM pages 64..511 (1MB..8MB) except 80..87 = physical segments
; 14h/15h, which the BIOS memory map uses behind E000h and F000h. Pages
; 80..83 are what an unmapped window shows, so an unmapped window never
; exposes another program's pages. That leaves 440 pages (7040KB).
;
; The BIOS reports the same SDRAM as extended memory (INT 15h AH=88h), so
; the driver makes that call return 0KB once it is installed.
; ===========================================================================

[BITS 16]
[CPU 186]
[ORG 0]

; ---------------------------------------------------------------------------
; DOS device driver header
; ---------------------------------------------------------------------------
DeviceHeader:
    dd  -1                      ; next driver
    dw  8000h                   ; character device
    dw  Strategy
    dw  Interrupt
    db  'EMMXXXX0'              ; standard EMM device name

; ---------------------------------------------------------------------------
; Constants
; ---------------------------------------------------------------------------
EMS_PORT_P0     equ 0260h       ; slot k page register = 0260h + 2*k
EMS_PORT_CTRL   equ 0268h
EMS_SIGNATURE   equ 454Dh       ; "EM"

PAGE_FRAME_SEG  equ 0E000h
BASE_PHYS_PAGE  equ 64          ; pool index 0 = SDRAM page 64 (1MB)
HOLE_START      equ 16          ; pool indexes >= 16 skip SDRAM pages 80..87
HOLE_SIZE       equ 8
UNMAP_PAGE      equ 80          ; slot k unmapped = SDRAM page 80 + k
NPAGES          equ 440         ; 448 - 8
MAXH            equ 64          ; handles 0..63, handle 0 = operating system
MAP_SIZE        equ 8           ; bytes of a full page map (4 page registers)

; INT 67h register frame, [bp+x] after the pushes in EmmHandler
F_AX            equ 0
F_AL            equ 0
F_AH            equ 1
F_BX            equ 2
F_BL            equ 2
F_CX            equ 4
F_DX            equ 6
F_SI            equ 8
F_DI            equ 10
F_ES            equ 14
F_DS            equ 16

; ---------------------------------------------------------------------------
; Resident data
; ---------------------------------------------------------------------------
req_ptr_off     dw 0
req_ptr_seg     dw 0
old_int15       dd 0

used_total      dw 0                    ; allocated pages (= used entries of ptab)
page_owner      times NPAGES db 0FFh    ; owning handle of each pool page, 0FFh = free
; Logical -> pool page table. Every handle owns a contiguous run of entries,
; ptab[h_start[h] .. h_start[h] + h_pages[h] - 1], so mapping is a lookup.
ptab            times NPAGES dw 0
h_active        times MAXH db 0
h_saved         times MAXH db 0         ; AH=47h context present
h_start         times MAXH dw 0
h_pages         times MAXH dw 0
h_save          times MAXH * 4 dw 0     ; AH=47h/48h page maps
h_name          times MAXH * 8 db 0
alt_ptr         dd 0                    ; AH=5Bh map register context area

; AH=57h move/exchange state. Side record: +0 type (0 conventional, 1 EMS),
; +1 handle, +3 position (dword: linear address, or byte offset within the
; handle), +7 segment, +9 offset, +11 bytes reachable from seg:offset.
S_TYPE          equ 0
S_HANDLE        equ 1
S_POS           equ 3
S_SEG           equ 7
S_OFF           equ 9
S_ROOM          equ 11
src_side        times 13 db 0
dst_side        times 13 db 0
mv_len          dd 0
mv_back         db 0                    ; 1 = copy from the end (overlapping move)
mv_xchg         db 0
mv_status       db 0
mv_ports        times 4 dw 0

; AH=55h/56h state. Map lists are copied here first: the caller's lists may
; live in a window the call itself remaps.
ml_end          db 2                    ; map_list passes: 1 = check only, 2 = check + map
ml_buf          times 4 * 4 db 0        ; new map list (logical, slot/segment) pairs
ml_old          times 4 * 4 db 0        ; AH=56h list mapped again on return
mc_target       dd 0
mc_mode         db 0                    ; 0 = slot numbers, 1 = segments
mc_newcnt       dw 0
mc_oldcnt       dw 0
CALL_STACK      equ 30                  ; AH=56h stack use, see fn56

fn_table:
    dw  fn40, fn41, fn42, fn43, fn44, fn45, fn46, fn47
    dw  fn48, fn_bad, fn_bad, fn4B, fn4C, fn4D, fn4E, fn4F
    dw  fn50, fn51, fn52, fn53, fn54, fn55, fn56, fn57
    dw  fn58, fn59, fn5A, fn5B, fn5C, fn5D

; ---------------------------------------------------------------------------
; Device driver strategy / interrupt
; ---------------------------------------------------------------------------
Strategy:
    mov [cs:req_ptr_off], bx
    mov [cs:req_ptr_seg], es
    retf

Interrupt:
    pushf
    pusha
    push ds
    push es
    lds bx, [cs:req_ptr_off]
    cmp byte [bx+2], 0          ; INIT?
    jne .other
    call InitDriver
    jmp short .done
.other:
    mov word [bx+12h], 0        ; nothing transferred
    mov word [bx+3], 0100h      ; done
.done:
    pop es
    pop ds
    popa
    popf
    retf

; ---------------------------------------------------------------------------
; INT 15h: hide the extended memory the pool lives in
; ---------------------------------------------------------------------------
Int15Handler:
    cmp ah, 88h
    jne .chain
    xor ax, ax                  ; 0KB extended memory
    push bp
    mov bp, sp
    and byte [bp+6], 0FEh       ; CF = 0 in the caller's flags
    pop bp
    iret
.chain:
    jmp far [cs:old_int15]

; ---------------------------------------------------------------------------
; INT 67h dispatcher. Functions run with DS = CS, BP = register frame,
; AL = caller's AL, and return the status in AH; results go to the frame.
; ---------------------------------------------------------------------------
EmmHandler:
    push ds
    push es
    push bp
    push di
    push si
    push dx
    push cx
    push bx
    push ax
    mov bp, sp
    cld
    push cs
    pop ds
    mov bl, ah
    sub bl, 40h
    jb .bad
    cmp bl, 5Dh - 40h
    ja .bad
    xor bh, bh
    shl bx, 1
    call [fn_table + bx]
    jmp short .exit
.bad:
    mov ah, 84h                 ; undefined function
.exit:
    mov [bp+F_AH], ah
    pop ax
    pop bx
    pop cx
    pop dx
    pop si
    pop di
    pop bp
    pop es
    pop ds
    iret

fn_bad:
    mov ah, 84h
    ret
bad_sub:
    mov ah, 8Fh                 ; undefined subfunction
    ret

; ---------------------------------------------------------------------------
; Helpers
; ---------------------------------------------------------------------------

; DX = handle -> CF = 0, SI = handle, BX = 2 * handle; CF = 1, AH = 83h if invalid
check_handle:
    cmp dx, MAXH
    jae .bad
    mov si, dx
    cmp byte [h_active + si], 0
    je .bad
    mov bx, dx
    shl bx, 1
    clc
    ret
.bad:
    mov ah, 83h
    stc
    ret

; AX = pool index -> AX = SDRAM page
pool2hw:
    cmp ax, HOLE_START
    jb .low
    add ax, HOLE_SIZE
.low:
    add ax, BASE_PHYS_PAGE
    ret

; AX = segment -> CF = 0, AL = slot; CF = 1, AH = 8Bh if not a frame window
seg2slot:
    sub ax, PAGE_FRAME_SEG
    test ax, 03FFh
    jnz .bad
    cmp ax, 0C00h
    ja .bad
    shr ax, 10
    clc
    ret
.bad:
    mov ah, 8Bh
    stc
    ret

; AL = slot, BX = logical page (0FFFFh = unmap), DX = handle -> AH = status
; Preserves everything but AX.
map_one:
    push cx
    push dx
    call xlate_one
    jc .ret
    mov dx, cx
    out dx, ax
    xor ah, ah
.ret:
    pop dx
    pop cx
    ret

; AL = slot, BX = logical page (0FFFFh = unmap), DX = handle ->
; CF = 0: AX = SDRAM page, CX = page register port; CF = 1: AH = status.
; Preserves BX, DX, SI, DI.
xlate_one:
    push bx
    push si
    push di
    cmp al, 3
    ja .badslot
    mov cl, al
    xor ch, ch
    cmp bx, 0FFFFh
    jne .map
    mov ax, UNMAP_PAGE
    add ax, cx
    jmp short .port
.map:
    mov di, bx
    call check_handle
    jc .ret
    cmp di, [h_pages + bx]
    jae .badlog
    add di, [h_start + bx]
    shl di, 1
    mov ax, [ptab + di]
    call pool2hw
.port:
    shl cx, 1
    add cx, EMS_PORT_P0
    clc
    jmp short .ret
.badlog:
    mov ah, 8Ah                 ; logical page out of range
    stc
    jmp short .ret
.badslot:
    mov ah, 8Bh                 ; bad physical page
    stc
.ret:
    pop di
    pop si
    pop bx
    ret

; ES:BX -> (count byte, far pointer to the list); DI = buffer in CS.
; Copies the list -> CX = entries; CF = 1, AH = 8Bh if more than 4.
; Preserves ES, BX, DI.
fetch_list:
    mov cl, [es:bx]
    xor ch, ch
    cmp cx, 4
    ja .bad
    push ds
    push es
    push si
    push di
    push cx
    lds si, [es:bx+1]
    push cs
    pop es
    shl cx, 1
    rep movsw
    pop cx
    pop di
    pop si
    pop es
    pop ds
    clc
    ret
.bad:
    mov ah, 8Bh
    stc
    ret

; Map CX (logical page, slot or segment) pairs at ES:DI for handle DX;
; BL = 0: slot numbers, 1: segments. Every entry is checked before the
; first one is mapped (with [ml_end] = 1 nothing is mapped).
; -> CF = 0, AH = 0, or CF = 1, AH = status. Preserves BX, CX, DX, SI, DI.
check_list:
    mov byte [ml_end], 1
    call map_list
    mov byte [ml_end], 2
    ret
map_list:
    push bx
    xor bh, bh                  ; pass: 0 check, 1 map
.pass:
    push di
    push cx
    jcxz .pass_done
.l: push cx
    mov ax, [es:di+2]
    test bl, bl
    jz .slot
    call seg2slot
    jc .err
.slot:
    cmp ax, 3
    ja .badslot
    push bx
    mov bx, [es:di]
    call xlate_one
    pop bx
    jc .err
    test bh, bh
    jz .next
    push dx
    mov dx, cx
    out dx, ax
    pop dx
.next:
    pop cx
    add di, 4
    loop .l
.pass_done:
    pop cx
    pop di
    inc bh
    cmp bh, [ml_end]
    jb .pass
    pop bx
    xor ah, ah                  ; also CF = 0
    ret
.badslot:
    mov ah, 8Bh
.err:
    pop cx
    pop cx
    pop di
    pop bx
    stc
    ret

; ES:DI <- the 4 page registers (8 bytes); DI advances. Preserves AX, DX.
save_map:
    push ax
    push dx
    mov dx, EMS_PORT_P0
.l: in ax, dx
    stosw
    inc dx
    inc dx
    cmp dx, EMS_PORT_P0 + 8
    jb .l
    pop dx
    pop ax
    ret

; page registers <- 4 words at ES:SI. Preserves AX, DX.
load_map:
    push ax
    push dx
    mov dx, EMS_PORT_P0
.l: mov ax, [es:si]
    out dx, ax
    inc si
    inc si
    inc dx
    inc dx
    cmp dx, EMS_PORT_P0 + 8
    jb .l
    pop dx
    pop ax
    ret

; DX = handle, CX = pages to add (must be free). Preserves all registers.
grow:
    pusha
    push es
    jcxz .done
    push cs
    pop es
    mov bx, dx
    shl bx, 1
    mov ax, [h_start + bx]
    add ax, [h_pages + bx]      ; AX = insertion point p
    ; ptab[p .. used-1] moves up by CX entries (copy from the top)
    push cx
    mov cx, [used_total]
    sub cx, ax
    jz .nomove
    mov si, [used_total]
    dec si
    shl si, 1
    add si, ptab
    pop di
    push di
    shl di, 1
    add di, si
    std
    rep movsw
    cld
.nomove:
    pop cx
    ; other handles starting at or after p move up too
    xor si, si
.adj:
    cmp si, dx
    je .adj_next
    cmp byte [h_active + si], 0
    je .adj_next
    mov di, si
    shl di, 1
    cmp [h_start + di], ax
    jb .adj_next
    add [h_start + di], cx
.adj_next:
    inc si
    cmp si, MAXH
    jb .adj
    ; ptab[p .. p+CX-1] <- free pool pages
    add [h_pages + bx], cx
    add [used_total], cx
    mov di, ax
    shl di, 1
    add di, ptab
    xor si, si
.fill:
    cmp byte [page_owner + si], 0FFh
    jne .fill_next
    mov [page_owner + si], dl
    mov [di], si
    inc di
    inc di
    dec cx
    jz .done
.fill_next:
    inc si
    jmp short .fill
.done:
    pop es
    popa
    ret

; DX = handle, CX = pages to drop from its end (<= its pages). Preserves all.
shrink:
    pusha
    push es
    jcxz .done
    push cs
    pop es
    mov bx, dx
    shl bx, 1
    mov ax, [h_start + bx]
    add ax, [h_pages + bx]      ; AX = p, end of the run
    ; free ptab[p-CX .. p-1]
    mov si, ax
    sub si, cx
    shl si, 1
    add si, ptab
    push cx
.free:
    mov di, [si]
    mov byte [page_owner + di], 0FFh
    inc si
    inc si
    loop .free
    pop cx
    ; ptab[p .. used-1] moves down by CX entries
    push cx
    mov di, ax
    sub di, cx
    shl di, 1
    add di, ptab
    mov si, ax
    shl si, 1
    add si, ptab
    mov cx, [used_total]
    sub cx, ax
    rep movsw
    pop cx
    sub [h_pages + bx], cx
    sub [used_total], cx
    ; other handles starting at or after p move down
    xor si, si
.adj:
    cmp si, dx
    je .adj_next
    cmp byte [h_active + si], 0
    je .adj_next
    mov di, si
    shl di, 1
    cmp [h_start + di], ax
    jb .adj_next
    sub [h_start + di], cx
.adj_next:
    inc si
    cmp si, MAXH
    jb .adj
.done:
    pop es
    popa
    ret

; ---------------------------------------------------------------------------
; INT 67h functions
; ---------------------------------------------------------------------------

; 40h: get status
fn40:
    xor ah, ah
    ret

; 41h: get page frame segment
fn41:
    mov word [bp+F_BX], PAGE_FRAME_SEG
    xor ah, ah
    ret

; 42h: get unallocated (BX) and total (DX) pages
fn42:
    mov ax, NPAGES
    sub ax, [used_total]
    mov [bp+F_BX], ax
    mov word [bp+F_DX], NPAGES
    xor ah, ah
    ret

; 43h: allocate BX pages (at least one) -> DX = handle
fn43:
    mov bx, [bp+F_BX]
    test bx, bx
    jnz alloc_pages
    mov ah, 89h
    ret

; 5Ah: allocate standard (AL=0) or raw (AL=1) pages, zero allowed
fn5A:
    cmp al, 1
    ja bad_sub
    mov bx, [bp+F_BX]
    ; fall through

; BX = pages -> DX = new handle
alloc_pages:
    cmp bx, NPAGES
    jbe .total_ok
    mov ah, 87h                 ; more than the total
    ret
.total_ok:
    mov ax, NPAGES
    sub ax, [used_total]
    cmp bx, ax
    jbe .free_ok
    mov ah, 88h                 ; more than the free pages
    ret
.free_ok:
    mov si, 1
.find:
    cmp byte [h_active + si], 0
    je .found
    inc si
    cmp si, MAXH
    jb .find
    mov ah, 85h                 ; no free handle
    ret
.found:
    mov byte [h_active + si], 1
    mov byte [h_saved + si], 0
    mov di, si
    shl di, 3
    xor ax, ax
    mov [h_name + di], ax
    mov [h_name + di + 2], ax
    mov [h_name + di + 4], ax
    mov [h_name + di + 6], ax
    mov di, si
    shl di, 1
    mov ax, [used_total]
    mov [h_start + di], ax
    mov word [h_pages + di], 0
    mov [bp+F_DX], si
    mov dx, si
    mov cx, bx
    call grow
    xor ah, ah
    ret

; 44h: map logical page BX of handle DX into slot AL
fn44:
    mov bx, [bp+F_BX]
    mov dx, [bp+F_DX]
    jmp map_one

; 45h: release handle DX
fn45:
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    cmp byte [h_saved + si], 0
    je .ok
    mov ah, 86h                 ; a saved page map still exists
    ret
.ok:
    mov cx, [h_pages + bx]
    call shrink
    test dx, dx
    jz .done                    ; handle 0 stays, with no pages
    mov byte [h_active + si], 0
.done:
    xor ah, ah
.ret:
    ret

; 46h: version 4.0
fn46:
    mov byte [bp+F_AL], 40h
    xor ah, ah
    ret

; 47h: save the page map for handle DX
fn47:
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    cmp byte [h_saved + si], 0
    je .ok
    mov ah, 8Dh                 ; already saved
    ret
.ok:
    mov byte [h_saved + si], 1
    shl si, 3
    lea di, [h_save + si]
    push cs
    pop es
    call save_map
    xor ah, ah
.ret:
    ret

; 48h: restore the page map saved for handle DX
fn48:
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    cmp byte [h_saved + si], 0
    jne .ok
    mov ah, 8Eh                 ; nothing saved
    ret
.ok:
    mov byte [h_saved + si], 0
    shl si, 3
    add si, h_save
    push cs
    pop es
    call load_map
    xor ah, ah
.ret:
    ret

; 4Bh: number of open handles
fn4B:
    xor bx, bx
    xor si, si
.l: cmp byte [h_active + si], 0
    je .n
    inc bx
.n: inc si
    cmp si, MAXH
    jb .l
    mov [bp+F_BX], bx
    xor ah, ah
    ret

; 4Ch: pages of handle DX
fn4C:
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    mov ax, [h_pages + bx]
    mov [bp+F_BX], ax
    xor ah, ah
.ret:
    ret

; 4Dh: ES:DI <- (handle, pages) for every open handle; BX = count
fn4D:
    mov es, [bp+F_ES]
    mov di, [bp+F_DI]
    xor bx, bx
    xor si, si
.l: cmp byte [h_active + si], 0
    je .n
    mov ax, si
    stosw
    push si
    shl si, 1
    mov ax, [h_pages + si]
    pop si
    stosw
    inc bx
.n: inc si
    cmp si, MAXH
    jb .l
    mov [bp+F_BX], bx
    xor ah, ah
    ret

; 4Eh: page map: 0 save to ES:DI, 1 restore from DS:SI, 2 both, 3 size
fn4E:
    cmp al, 3
    ja bad_sub
    jne .not_size
    mov byte [bp+F_AL], MAP_SIZE
    xor ah, ah
    ret
.not_size:
    cmp al, 1
    je .restore
    mov es, [bp+F_ES]
    mov di, [bp+F_DI]
    call save_map
    cmp al, 2
    jne .ok
.restore:
    mov es, [bp+F_DS]
    mov si, [bp+F_SI]
    call load_map
.ok:
    xor ah, ah
    ret

; 4Fh: partial page map. 0: DS:SI = segment list -> ES:DI; 1: restore
; from DS:SI; 2: BX segments -> AL = bytes. Saved format: count, then
; (segment, page register value) pairs.
fn4F:
    cmp al, 2
    ja bad_sub
    jne .not_size
    mov ax, [bp+F_BX]
    cmp ax, 4
    ja .too_many
    shl ax, 2
    add al, 2
    mov [bp+F_AL], al
    xor ah, ah
    ret
.not_size:
    push ds
    mov ds, [bp+F_DS]
    mov si, [bp+F_SI]
    cmp al, 1
    je .restore
    mov es, [bp+F_ES]
    mov di, [bp+F_DI]
    lodsw
    mov cx, ax
    cmp cx, 4
    ja .too_many_ds
    stosw
    jcxz .ok
.save:
    lodsw
    stosw
    call seg2slot
    jc .err
    xor ah, ah
    mov dx, ax
    shl dx, 1
    add dx, EMS_PORT_P0
    in ax, dx
    stosw
    loop .save
    jmp short .ok
.restore:
    lodsw
    mov cx, ax
    cmp cx, 4
    ja .too_many_ds
    jcxz .ok
.load:
    lodsw
    call seg2slot
    jc .err
    xor ah, ah
    mov dx, ax
    shl dx, 1
    add dx, EMS_PORT_P0
    lodsw
    out dx, ax
    loop .load
.ok:
    pop ds
    xor ah, ah
    ret
.err:
    pop ds
    ret
.too_many_ds:
    pop ds
.too_many:
    mov ah, 0A3h                ; bad segment count
    ret

; 50h: map CX pages of handle DX from the (logical, slot/segment) list at
; DS:SI. AL = 0: slot numbers, AL = 1: segments.
fn50:
    cmp al, 1
    ja bad_sub
    mov ch, al
    mov cl, 0
    mov dx, [bp+F_DX]
    mov di, [bp+F_CX]
    mov es, [bp+F_DS]
    mov si, [bp+F_SI]
    test di, di
    jz .ok
.l: mov bx, [es:si]
    mov ax, [es:si+2]
    add si, 4
    test ch, ch
    jz .slot
    call seg2slot
    jc .ret
    jmp short .map
.slot:
    cmp ax, 3
    ja .badslot
.map:
    call map_one
    test ah, ah
    jnz .ret
    dec di
    jnz .l
.ok:
    xor ah, ah
.ret:
    ret
.badslot:
    mov ah, 8Bh
    ret

; 51h: resize handle DX to BX pages -> BX = its pages
fn51:
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    mov ax, [bp+F_BX]
    mov cx, [h_pages + bx]
    cmp ax, NPAGES
    ja .total
    sub ax, cx
    jb .smaller
    mov cx, ax                  ; pages to add
    mov ax, NPAGES
    sub ax, [used_total]
    cmp cx, ax
    ja .free
    call grow
    jmp short .ok
.smaller:
    neg ax
    mov cx, ax
    call shrink
.ok:
    xor ah, ah
    jmp short .pages
.total:
    mov ah, 87h
    jmp short .pages
.free:
    mov ah, 88h
.pages:
    mov cx, [h_pages + bx]
    mov [bp+F_BX], cx
.ret:
    ret

; 52h: handle attribute: only volatile handles
fn52:
    cmp al, 2
    ja bad_sub
    je .capability
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    cmp al, 1
    je .set
    mov byte [bp+F_AL], 0       ; volatile
    xor ah, ah
    ret
.set:
    mov ah, 0
    cmp byte [bp+F_BL], 0
    je .ret
    mov ah, 91h                 ; non-volatile not supported
    cmp byte [bp+F_BL], 1
    je .ret
    mov ah, 90h                 ; undefined attribute
    ret
.capability:
    mov byte [bp+F_AL], 0
    xor ah, ah
.ret:
    ret

; DS:SI (caller) = 8-byte name -> CF = 0, DX = handle with that name;
; CF = 1 if none. ZF = 1 (with CF = 1) if the name is all zeros.
find_name:
    push es
    push di
    push cx
    mov es, [bp+F_DS]
    mov si, [bp+F_SI]
    mov ax, [es:si]
    or ax, [es:si+2]
    or ax, [es:si+4]
    or ax, [es:si+6]
    jz .none
    xor dx, dx
.l: mov di, dx
    cmp byte [h_active + di], 0
    je .n
    shl di, 3
    add di, h_name
    push si
    mov cx, 4
.cmp:
    mov ax, [es:si]
    cmp ax, [di]
    jne .diff
    inc si
    inc si
    inc di
    inc di
    loop .cmp
    pop si
    clc
    jmp short .ret
.diff:
    pop si
.n: inc dx
    cmp dx, MAXH
    jb .l
    or dx, dx                   ; ZF = 0
.none:
    stc
.ret:
    pop cx
    pop di
    pop es
    ret

; 53h: handle name: 0 get to ES:DI, 1 set from DS:SI
fn53:
    cmp al, 1
    ja bad_sub
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    shl si, 3
    add si, h_name
    cmp al, 1
    je .set
    mov es, [bp+F_ES]
    mov di, [bp+F_DI]
    movsw
    movsw
    movsw
    movsw
    xor ah, ah
.ret:
    ret
.set:
    mov di, si                  ; DI = this handle's name
    push dx
    call find_name
    pop bx
    jc .new_name                ; unused or all-zero name
    cmp dx, bx
    je .new_name                ; already this handle's own name
    mov ah, 0A1h                ; name in use
    ret
.new_name:
    push ds
    push cs
    pop es
    mov si, [bp+F_SI]
    mov ds, [bp+F_DS]
    movsw
    movsw
    movsw
    movsw
    pop ds
    xor ah, ah
    ret

; 54h: handle directory: 0 list to ES:DI, 1 search name at DS:SI, 2 total
fn54:
    cmp al, 2
    ja bad_sub
    je .total
    cmp al, 1
    je .search
    mov es, [bp+F_ES]
    mov di, [bp+F_DI]
    xor bx, bx
    xor dx, dx
.l: mov si, dx
    cmp byte [h_active + si], 0
    je .n
    mov ax, dx
    stosw
    shl si, 3
    add si, h_name
    movsw
    movsw
    movsw
    movsw
    inc bx
.n: inc dx
    cmp dx, MAXH
    jb .l
    mov [bp+F_AL], bl
    xor ah, ah
    ret
.search:
    call find_name
    jnc .found
    mov ah, 0A1h                ; all-zero name
    jz .ret
    mov ah, 0A0h                ; not found
    ret
.found:
    mov [bp+F_DX], dx
    xor ah, ah
.ret:
    ret
.total:
    mov word [bp+F_BX], MAXH
    xor ah, ah
    ret

; 55h: map and jump. AL = 0: slot numbers, 1: segments; DX = handle;
; DS:SI -> target (dd), map count (db), map list (dd). On success control
; goes to the target with every register as on entry except AX (AH = 0).
fn55:
    cmp al, 1
    ja bad_sub
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    push ax                     ; AL = mode
    mov es, [bp+F_DS]
    mov bx, [bp+F_SI]
    mov ax, [es:bx]
    mov [mc_target], ax
    mov ax, [es:bx+2]
    mov [mc_target+2], ax
    add bx, 4
    mov di, ml_buf
    call fetch_list
    pop bx                      ; BL = mode (flags kept)
    jc .ret
    push cs
    pop es
    call map_list
    jc .ret
    mov ax, [mc_target]         ; the IRET goes to the target
    mov [bp+18], ax
    mov ax, [mc_target+2]
    mov [bp+20], ax
    xor ah, ah
.ret:
    ret

; 56h: map and call. AL = 0: slot numbers, 1: segments, 2: stack space
; (BX); DX = handle; DS:SI -> target (dd), new map count (db), new map
; list (dd), old map count (db), old map list (dd), 8 reserved bytes.
; The new map is mapped and the target is called with every register as on
; entry except AX; its RETF lands in call_ret, which maps the old list and
; returns to the caller with the target's registers and AH = status.
;
; Caller's stack while the target runs (CALL_STACK = 30 bytes, from the
; target's SP up to the caller's SP before INT 67h):
;   +0  call_ret (far)    +4  handle    +6  old count (lo), mode (hi)
;   +8  old list (16)     +24 caller IP, CS, FLAGS (the INT 67h frame)
fn56:
    cmp al, 2
    ja bad_sub
    jne .call
    mov word [bp+F_BX], CALL_STACK
    xor ah, ah
    ret
.call:
    mov dx, [bp+F_DX]
    call check_handle
    jc .ret
    mov [mc_mode], al
    mov es, [bp+F_DS]
    mov bx, [bp+F_SI]
    mov ax, [es:bx]
    mov [mc_target], ax
    mov ax, [es:bx+2]
    mov [mc_target+2], ax
    add bx, 4
    mov di, ml_buf
    call fetch_list
    jc .ret
    mov [mc_newcnt], cx
    add bx, 5
    mov di, ml_old
    call fetch_list
    jc .ret
    mov [mc_oldcnt], cx
    push cs
    pop es
    mov bl, [mc_mode]
    call check_list             ; the old list must be valid as well
    jc .ret
    mov di, ml_buf
    mov cx, [mc_newcnt]
    call map_list
    jc .ret
    ; Build the frame below the INT 67h frame (bp+18). The register frame
    ; moves from bp+0 to bp-30; SP goes there first so nothing pushed
    ; afterwards can land on the words being written.
    mov sp, bp
    sub sp, 30
    xor si, si
.regs:
    mov ax, [bp+si]
    mov [bp+si-30], ax
    inc si
    inc si
    cmp si, 18
    jb .regs
    xor si, si
.old:
    mov ax, [ml_old + si]
    mov [bp+si+2], ax
    inc si
    inc si
    cmp si, 16
    jb .old
    mov al, [mc_oldcnt]
    mov ah, [mc_mode]
    mov [bp+0], ax
    mov [bp-2], dx              ; handle
    mov word [bp-6], call_ret
    mov [bp-4], cs
    mov ax, [mc_target]         ; IRET frame to the target, caller's flags
    mov [bp-12], ax
    mov ax, [mc_target+2]
    mov [bp-10], ax
    mov ax, [bp+22]
    mov [bp-8], ax
    mov byte [bp-30+F_AH], 0
    pop ax
    pop bx
    pop cx
    pop dx
    pop si
    pop di
    pop bp
    pop es
    pop ds
    iret
.ret:
    ret

; The target's RETF of AH=56h comes here, SP -> handle (see fn56).
call_ret:
    cli
    push ds
    push es
    push bp
    push di
    push si
    push dx
    push cx
    push bx
    push ax
    mov bp, sp
    push cs
    pop ds
    mov dx, [bp+18]             ; handle
    mov cx, [bp+20]
    mov bl, ch                  ; mode
    xor ch, ch                  ; old count
    push ss
    pop es
    lea di, [bp+22]             ; old list
    call map_list
    mov [bp+F_AH], ah
    pop ax
    pop bx
    pop cx
    pop dx
    pop si
    pop di
    pop bp
    pop es
    pop ds
    add sp, 20                  ; handle, count/mode, old list
    iret                        ; INT 67h frame: back to the caller

; 58h: mappable physical address array: 0 to ES:DI, 1 count only
fn58:
    cmp al, 1
    ja bad_sub
    mov word [bp+F_CX], 4
    je .ok
    mov es, [bp+F_ES]
    mov di, [bp+F_DI]
    mov ax, PAGE_FRAME_SEG
    xor bx, bx
.l: stosw
    xchg ax, bx
    stosw
    xchg ax, bx
    add ax, 0400h
    inc bx
    cmp bx, 4
    jb .l
.ok:
    xor ah, ah
    ret

; 59h: hardware information: 0 to ES:DI, 1 raw page counts
fn59:
    cmp al, 1
    ja bad_sub
    je .counts
    mov es, [bp+F_ES]
    mov di, [bp+F_DI]
    mov ax, 0400h               ; raw page = 16KB, in paragraphs
    stosw
    xor ax, ax                  ; no alternate register sets
    stosw
    mov ax, MAP_SIZE            ; context save area size
    stosw
    xor ax, ax                  ; no DMA register sets, standard DMA
    stosw
    stosw
    xor ah, ah
    ret
.counts:
    jmp fn42

; 5Bh: alternate map register set, emulated with a context save area
fn5B:
    cmp al, 8
    ja bad_sub
    cmp al, 2
    jb .getset
    je .size
    cmp al, 3
    je .alloc
    cmp al, 5
    je .alloc
    ; 4, 6, 7, 8: only set 0 exists
    cmp byte [bp+F_BL], 0
    jne .noset
    xor ah, ah
    ret
.alloc:
    mov byte [bp+F_BL], 0       ; no sets to give out
    xor ah, ah
    ret
.size:
    mov word [bp+F_DX], MAP_SIZE
    xor ah, ah
    ret
.getset:
    cmp al, 1
    je .set
    ; get: current map -> the registered context area, return its address
    mov byte [bp+F_BL], 0
    les di, [alt_ptr]
    mov [bp+F_ES], es
    mov [bp+F_DI], di
    mov ax, es
    or ax, di
    jz .ok
    call save_map
.ok:
    xor ah, ah
    ret
.set:
    cmp byte [bp+F_BL], 0
    jne .noset
    mov es, [bp+F_ES]
    mov si, [bp+F_DI]
    mov [alt_ptr], si
    mov [alt_ptr + 2], es
    mov ax, es
    or ax, si
    jz .ok
    call load_map
    jmp short .ok
.noset:
    mov ah, 9Ch                 ; alternate register sets not supported
    ret

; 5Ch: prepare for warm boot
fn5C:
    xor ah, ah
    ret

; 5Dh: enable/disable OS functions (always allowed)
fn5D:
    cmp al, 2
    ja bad_sub
    xor ah, ah
    ret

; ---------------------------------------------------------------------------
; 57h: move (AL=0) or exchange (AL=1) a memory region; DS:SI = descriptor:
; +0 dword length, +4 source type, +5 handle, +7 offset, +9 segment/page,
; +0Bh destination type, +0Ch handle, +0Eh offset, +10h segment/page.
; ---------------------------------------------------------------------------
fn57:
    cmp al, 1
    ja bad_sub
    mov [mv_xchg], al
    mov byte [mv_back], 0
    mov byte [mv_status], 0
    mov es, [bp+F_DS]
    mov di, [bp+F_SI]
    mov ax, [es:di]
    mov [mv_len], ax
    mov ax, [es:di+2]
    mov [mv_len + 2], ax
    mov bx, src_side
    add di, 4
    call mv_side
    jc .ret
    mov bx, dst_side
    add di, 7
    call mv_side
    jc .ret
    ; length: 0 does nothing, more than 1MB is an error
    mov ax, [mv_len]
    mov dx, [mv_len + 2]
    mov cx, ax
    or cx, dx
    jz .ok
    cmp dx, 10h
    jb .len_ok
    ja .too_long
    test ax, ax
    jz .len_ok
.too_long:
    mov ah, 96h
    ret
.len_ok:
    mov bx, src_side
    call mv_check
    jc .ret
    mov bx, dst_side
    call mv_check
    jc .ret
    call mv_overlap
    jc .ret
    ; save the page registers, copy, restore them
    push cs
    pop es
    mov di, mv_ports
    call save_map
.loop:
    mov ax, [mv_len]
    or ax, [mv_len + 2]
    jz .copied
    mov bx, src_side
    xor cl, cl
    call mv_ptr
    mov bx, dst_side
    mov cl, 1
    call mv_ptr
    ; CX = min(length, rooms, 8000h)
    mov cx, 8000h
    cmp word [mv_len + 2], 0
    jne .c1
    cmp [mv_len], cx
    jae .c1
    mov cx, [mv_len]
.c1:
    cmp cx, [src_side + S_ROOM]
    jbe .c2
    mov cx, [src_side + S_ROOM]
.c2:
    cmp cx, [dst_side + S_ROOM]
    jbe .c3
    mov cx, [dst_side + S_ROOM]
.c3:
    push cx
    mov es, [dst_side + S_SEG]
    mov di, [dst_side + S_OFF]
    mov si, [src_side + S_OFF]
    mov al, [mv_back]
    mov ah, [mv_xchg]
    push ds
    mov ds, [cs:src_side + S_SEG]
    test ah, ah
    jnz .xchg
    test al, al
    jz .fwd
    std
.fwd:
    rep movsb
    cld
    jmp short .moved
.xchg:
    mov al, [si]
    xchg al, [es:di]
    mov [si], al
    inc si
    inc di
    loop .xchg
.moved:
    pop ds
    pop cx
    sub [mv_len], cx
    sbb word [mv_len + 2], 0
    mov bx, src_side
    call mv_advance
    mov bx, dst_side
    call mv_advance
    jmp .loop
.copied:
    push cs
    pop es
    mov si, mv_ports
    call load_map
.ok:
    mov ah, [mv_status]
.ret:
    ret

; ES:DI = descriptor side (type, handle, offset, segment/page), BX = side
; record -> position filled in; CF = 1, AH = error
mv_side:
    mov al, [es:di]
    mov [bx + S_TYPE], al
    mov dx, [es:di+1]
    mov [bx + S_HANDLE], dx
    mov cx, [es:di+3]           ; offset
    mov dx, [es:di+5]           ; segment or logical page
    cmp al, 1
    ja .bad_type
    je .ems
    ; conventional: linear = segment * 16 + offset
    mov ax, dx
    shl ax, 4
    shr dx, 12
    add ax, cx
    adc dx, 0
    jmp short .store
.ems:
    cmp cx, 4000h
    jae .bad_off
    ; position = page * 4000h + offset
    mov ax, dx
    shl ax, 14
    shr dx, 2
    add ax, cx
.store:
    mov [bx + S_POS], ax
    mov [bx + S_POS + 2], dx
    clc
    ret
.bad_type:
    mov ah, 98h
    stc
    ret
.bad_off:
    mov ah, 95h
    stc
    ret

; BX = side record: the whole region must exist -> CF = 1, AH = error
mv_check:
    mov ax, [bx + S_POS]
    mov dx, [bx + S_POS + 2]
    add ax, [mv_len]
    adc dx, [mv_len + 2]
    sub ax, 1
    sbb dx, 0                   ; DX:AX = last byte
    cmp byte [bx + S_TYPE], 0
    jne .ems
    cmp dx, 10h
    jb .ok
    mov ah, 0A2h                ; wraps past 1MB
    stc
    ret
.ems:
    shl dx, 2
    shr ax, 14
    or ax, dx
    mov di, ax                  ; DI = last page
    push bx
    mov dx, [bx + S_HANDLE]
    call check_handle           ; BX = 2 * handle
    jc .err_pop
    mov cx, [h_pages + bx]
    pop bx
    cmp di, cx
    jb .ok
    ; first page in range?
    mov ax, [bx + S_POS]
    mov dx, [bx + S_POS + 2]
    shl dx, 2
    shr ax, 14
    or ax, dx
    cmp ax, cx
    mov ah, 8Ah                 ; first page out of range
    jae .err
    mov ah, 93h                 ; region runs past the handle's pages
.err:
    stc
    ret
.err_pop:
    pop bx
    ret
.ok:
    clc
    ret

; overlap between source and destination -> move backwards (status 92h)
; when needed; CF = 1, AH = 97h for an overlapping exchange
mv_overlap:
    mov al, [src_side + S_TYPE]
    cmp al, [dst_side + S_TYPE]
    jne .none
    test al, al
    jz .same
    mov ax, [src_side + S_HANDLE]
    cmp ax, [dst_side + S_HANDLE]
    jne .none
.same:
    ; overlap if src < dst + len and dst < src + len
    mov ax, [dst_side + S_POS]
    mov dx, [dst_side + S_POS + 2]
    add ax, [mv_len]
    adc dx, [mv_len + 2]
    cmp dx, [src_side + S_POS + 2]
    jb .none
    ja .t2
    cmp ax, [src_side + S_POS]
    jbe .none
.t2:
    mov ax, [src_side + S_POS]
    mov dx, [src_side + S_POS + 2]
    add ax, [mv_len]
    adc dx, [mv_len + 2]
    cmp dx, [dst_side + S_POS + 2]
    jb .none
    ja .overlap
    cmp ax, [dst_side + S_POS]
    jbe .none
.overlap:
    cmp byte [mv_xchg], 0
    je .move
    mov ah, 97h
    stc
    ret
.move:
    mov byte [mv_status], 92h
    ; destination above source: copy from the last byte down
    mov ax, [dst_side + S_POS]
    mov dx, [dst_side + S_POS + 2]
    cmp dx, [src_side + S_POS + 2]
    jb .none
    ja .back
    cmp ax, [src_side + S_POS]
    jbe .none
.back:
    mov byte [mv_back], 1
    mov ax, [mv_len]
    mov dx, [mv_len + 2]
    sub ax, 1
    sbb dx, 0
    add [src_side + S_POS], ax
    adc [src_side + S_POS + 2], dx
    add [dst_side + S_POS], ax
    adc [dst_side + S_POS + 2], dx
.none:
    clc
    ret

; BX = side record, CL = slot for an EMS side -> segment, offset, room
mv_ptr:
    mov ax, [bx + S_POS]
    mov dx, [bx + S_POS + 2]
    cmp byte [bx + S_TYPE], 0
    jne .ems
    ; conventional
    mov si, ax                  ; SI = linear low word
    shr dx, 1
    rcr ax, 1
    shr dx, 1
    rcr ax, 1
    shr dx, 1
    rcr ax, 1
    shr dx, 1
    rcr ax, 1                   ; AX = linear >> 4
    cmp byte [mv_back], 0
    jne .conv_back
    and si, 0Fh
    mov [bx + S_SEG], ax
    mov [bx + S_OFF], si
    mov word [bx + S_ROOM], 8000h
    ret
.conv_back:
    ; leave up to 8000h bytes below the position inside the segment
    sub ax, 07FFh
    jae .cb1
    xor ax, ax
.cb1:
    mov [bx + S_SEG], ax
    shl ax, 4
    sub si, ax                  ; offset = linear - segment * 16
    mov [bx + S_OFF], si
    inc si
    mov [bx + S_ROOM], si
    ret
.ems:
    mov si, ax
    and si, 3FFFh               ; offset in the page
    shl dx, 2
    shr ax, 14
    or ax, dx                   ; logical page
    push bx
    mov dx, [bx + S_HANDLE]
    mov bx, ax
    mov al, cl
    call map_one
    pop bx
    xor ch, ch
    mov ax, cx
    shl ax, 10
    add ax, PAGE_FRAME_SEG
    mov [bx + S_SEG], ax
    mov [bx + S_OFF], si
    cmp byte [mv_back], 0
    jne .ems_back
    neg si
    add si, 4000h
    mov [bx + S_ROOM], si
    ret
.ems_back:
    inc si
    mov [bx + S_ROOM], si
    ret

; BX = side record, CX = bytes just copied -> position moves on
mv_advance:
    cmp byte [mv_back], 0
    jne .back
    add [bx + S_POS], cx
    adc word [bx + S_POS + 2], 0
    ret
.back:
    sub [bx + S_POS], cx
    sbb word [bx + S_POS + 2], 0
    ret

; ---------------------------------------------------------------------------
; Initialization (discarded after boot)
; ---------------------------------------------------------------------------
InitDriver:
    push ds
    push bx
    push cs
    pop ds

    mov dx, msg_banner
    mov ah, 9
    int 21h

    mov dx, EMS_PORT_CTRL
    in  ax, dx
    cmp ax, EMS_SIGNATURE
    je  .hw_found

    mov dx, msg_no_hw
    mov ah, 9
    int 21h
    pop bx
    pop ds
    mov word [bx+3], 810Ch      ; error, general failure
    mov word [bx+0Eh], 0        ; keep nothing resident
    mov [bx+10h], cs
    ret

.hw_found:
    ; all windows unmapped, then enable the E000h frame
    mov ax, UNMAP_PAGE
    mov dx, EMS_PORT_P0
.unmap:
    out dx, ax
    inc ax
    inc dx
    inc dx
    cmp dx, EMS_PORT_P0 + 8
    jb .unmap
    mov dx, EMS_PORT_CTRL
    mov ax, 0001h
    out dx, ax

    mov byte [h_active], 1      ; handle 0 belongs to the operating system

    mov ax, 3515h
    int 21h
    mov [old_int15], bx
    mov [old_int15 + 2], es
    mov ax, 2515h
    mov dx, Int15Handler
    int 21h
    mov ax, 2567h
    mov dx, EmmHandler
    int 21h

    mov dx, msg_ok
    mov ah, 9
    int 21h

    pop bx
    pop ds
    mov word [bx+0Eh], InitDriver   ; end of the resident part
    mov [bx+10h], cs
    mov word [bx+3], 0100h          ; done
    ret

msg_banner  db 0Dh, 0Ah, 'Next186 LIM EMS 4.0 driver v2.0', 0Dh, 0Ah, '$'
msg_no_hw   db 'ERROR: Next186 EMS hardware not found at port 268h', 0Dh, 0Ah, '$'
msg_ok      db '7040KB expanded memory (440 pages), page frame E000h', 0Dh, 0Ah, 0Dh, 0Ah, '$'
