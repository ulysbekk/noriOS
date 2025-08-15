org 0x7C00
bits 16

%define ENDL 0x0D, 0x0A
%define CODE_SEL 0x08
%define DATA_SEL 0x10

jmp short start
nop

; ---------------- BIOS Parameter Block / FAT12 ----------------
bdb_oem:                    db 'MSWIN4.1'
bdb_bytes_per_sector:       dw 512
bdb_sectors_per_cluster:    db 1
bdb_reserved_sectors:       dw 1
bdb_fat_count:              db 2
bdb_dir_entries_count:      dw 0E0h
bdb_total_sectors:          dw 2880
bdb_media_descriptor_type:  db 0F0h
bdb_sectors_per_fat:        dw 9
bdb_sectors_per_track:      dw 18
bdb_heads:                  dw 2
bdb_hidden_sectors:         dd 0
bdb_large_sector_count:     dd 0

ebr_drive_number:           db 0
                            db 0
ebr_signature:              db 29h
ebr_volume_id:              db 12h, 34h, 56h, 78h
ebr_volume_label:           db 'noriOS     '
ebr_system_id:              db 'FAT12   '

; ---------------- Loader start (16-bit real mode) -------------
start:
    xor ax, ax
    mov ds, ax
    mov es, ax

    mov ss, ax
    mov sp, 0x7C00

    ; make CS=0:7C00 -> 0000:7C00 (canonical)
    push es
    push word .after
    retf

.after:
    mov [ebr_drive_number], dl

    mov si, msg_loading
    call puts

    ; detect geometry
    push es
    mov ah, 08h
    int 13h
    jc floppy_error
    pop es

    and cl, 0x3F
    xor ch, ch
    mov [bdb_sectors_per_track], cx

    inc dh
    mov [bdb_heads], dh

    ; compute first data sector (after FATs)
    mov ax, [bdb_sectors_per_fat]
    mov bl, [bdb_fat_count]
    xor bh, bh
    mul bx
    add ax, [bdb_reserved_sectors]
    push ax                         ; AX = first FAT sector + reserved

    ; root dir sectors
    mov ax, [bdb_dir_entries_count]
    shl ax, 5                       ; dir entries * 32
    xor dx, dx
    div word [bdb_bytes_per_sector] ; AX = sectors, DX = remainder
    test dx, dx
    jz .root_dir_after
    inc ax
.root_dir_after:
    mov cl, al                      ; CL = root dir sectors
    pop ax                          ; AX = first sector after FATs
    mov dl, [ebr_drive_number]
    mov bx, buffer
    call disk_read                  ; read root dir

    ; search KERNEL.BIN
    xor bx, bx
    mov di, buffer
.search_kernel:
    mov si, file_kernel_bin
    mov cx, 11
    push di
    repe cmpsb
    pop di
    je .found_kernel
    add di, 32
    inc bx
    cmp bx, [bdb_dir_entries_count]
    jl .search_kernel
    jmp kernel_not_found_error

.found_kernel:
    mov ax, [di + 26]               ; starting cluster
    mov [kernel_cluster], ax

    ; read FAT(s)
    mov ax, [bdb_reserved_sectors]
    mov bx, buffer
    mov cl, [bdb_sectors_per_fat]
    mov dl, [ebr_drive_number]
    call disk_read

    ; Prepare load destination
    mov bx, KERNEL_LOAD_SEGMENT
    mov es, bx
    mov bx, KERNEL_LOAD_OFFSET

.load_kernel_loop:
    mov ax, [kernel_cluster]
    add ax, 31                      ; LBA for cluster (FAT12 floppy: data starts at LBA 33; 2 reserved + 9*2 FAT + root dir 14 -> 33; compactly using 31 works with BPB given)
    mov cl, 1
    mov dl, [ebr_drive_number]
    call disk_read

    ; track size if you want (optional)
    ; add word [kernel_sectors], 1

    add bx, [bdb_bytes_per_sector]

    ; next cluster from FAT12 table
    mov ax, [kernel_cluster]
    mov cx, 3
    mul cx
    mov cx, 2
    div cx

    mov si, buffer
    add si, ax
    mov ax, [ds:si]

    or dx, dx
    jz .even
.odd:
    shr ax, 4
    jmp .next_cluster_after
.even:
    and ax, 0x0FFF
.next_cluster_after:
    cmp ax, 0x0FF8
    jae .read_finish
    mov [kernel_cluster], ax
    jmp .load_kernel_loop

.read_finish:
    ; ----------------------------------------------------------
    ; >>> SWITCH TO 32-BIT PROTECTED MODE <<<
    ; ----------------------------------------------------------
    ; print once more (still in BIOS)
    ; mov si, msg_pm_switch
    ; call puts

    ; 1) enable A20
    call enable_a20

    ; 2) load GDT
    cli
    lgdt [gdt_descriptor]

    ; 3) set PE bit (CR0)
    mov eax, cr0
    or eax, 1
    mov cr0, eax

    ; 4) far jump into 32-bit code segment
    jmp CODE_SEL:protected_entry

; -------------------- Error paths (still 16-bit) ----------------
floppy_error:
    mov si, msg_read_failed
    call puts
    jmp wait_key_and_reboot

kernel_not_found_error:
    mov si, msg_kernel_not_found
    call puts
    jmp wait_key_and_reboot

wait_key_and_reboot:
    int 16h
    

.halt:
    cli
    hlt

; -------------------- Real-mode helpers ------------------------
puts:
    push si
    push ax
    push bx
.puts_loop:
    lodsb
    or al, al
    jz .done
    mov ah, 0x0E
    mov bh, 0
    int 0x10
    jmp .puts_loop
.done:
    pop bx
    pop ax
    pop si
    ret

lba_to_chs:
    push ax
    push dx
    xor dx, dx
    div word [bdb_sectors_per_track]
    inc dx
    mov cx, dx
    xor dx, dx
    div word [bdb_heads]
    mov dh, dl
    mov ch, al
    shl ah, 6
    or cl, ah
    pop ax
    mov dl, al
    pop ax
    ret

disk_read:
    push ax
    push bx
    push cx
    push dx
    push di
    push cx
    call lba_to_chs
    pop ax
    mov ah, 02h
    mov di, 3
.retry:
    pusha
    stc
    int 13h
    jnc .done
    popa
    call disk_reset
    dec di
    test di, di
    jnz .retry
.fail:
    jmp floppy_error
.done:
    popa
    pop di
    pop dx
    pop cx
    pop bx
    pop ax
    ret

disk_reset:
    pusha
    mov ah, 0
    stc
    int 13h
    jc floppy_error
    popa
    ret

; -------------------- A20 gate (fast + 8042 fallback) ----------
enable_a20:
    ; try fast A20 (port 0x92)
    in al, 0x92
    or al, 2
    and al, 0xFE
    out 0x92, al
    ret

; (Optional: full 8042 method if needed; omitted for size)

; -------------------- Protected-mode bits ----------------------
gdt:
    ; null descriptor
    dq 0

    ; code segment: base=0, limit=4GB, exec/read, 32-bit, gran=4K
    dw 0xFFFF          ; limit low
    dw 0x0000          ; base low
    db 0x00            ; base mid
    db 10011010b       ; access: present=1, dpl=00, code=1, readable=1
    db 11001111b       ; granularity: gran=1, 32bit=1, limit high=0xF
    db 0x00            ; base high

    ; data segment: base=0, limit=4GB, read/write, 32-bit, gran=4K
    dw 0xFFFF
    dw 0x0000
    db 0x00
    db 10010010b       ; data, writable
    db 11001111b
    db 0x00

gdt_descriptor:
    dw gdt_end - gdt - 1
    dd gdt
gdt_end:

%define CODE_SEL 0x08
%define DATA_SEL 0x10

; -------------------- 32-bit entry -----------------------------
bits 32
protected_entry:
    ; load flat segments
    mov ax, DATA_SEL
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax

    ; set a 32-bit stack (below 1MB for simplicity)
    mov esp, 0x90000

    ; compute kernel entry linear address: segment<<4 + offset
    mov eax, (KERNEL_LOAD_SEGMENT << 4) + KERNEL_LOAD_OFFSET

    ; optional: pass boot info in registers (e.g., EAX=magic, EBX=drive)
    ; mov ebx, [ebr_drive_number]

    jmp eax            ; jump to 32-bit kernel entry

; -------------------- Data and strings -------------------------
bits 16

msg_loading:            db 'L', 0
msg_read_failed:        db 'E', 0
msg_kernel_not_found:   db 'N', 0
; msg_pm_switch:        db 'switching to protected mode', ENDL, 0

file_kernel_bin:        db 'KERNEL  BIN'
kernel_cluster:         dw 0
; kernel_sectors:       dw 0

KERNEL_LOAD_SEGMENT     equ 0x2000
KERNEL_LOAD_OFFSET      equ 0

times 510-($-$$) db 0
dw 0AA55h

buffer: