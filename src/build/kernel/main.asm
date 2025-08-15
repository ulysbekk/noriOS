; kernel32.asm
; build: nasm -f bin kernel32.asm -o KERNEL.BIN

bits 32
org 0x00020000            ; must match the bootloader's jump target

%define VGA_MEM       0xB8000
%define VGA_COLS      80
%define VGA_ROWS      25
%define WHITE_ON_BLACK 0x07

; ------------------------------------------------------------------
; Entry
; ------------------------------------------------------------------
start:
    ; Segments should already be flat (bootloader did GDT + pm switch)
    ; But if you want to be paranoid, you can leave them alone here.

    call vga_clear

    mov esi, msg_hello
    call puts

    ; Simple shell loop
.shell:
    mov esi, prompt
    call puts
    mov edi, input_buf
    mov ecx, input_buf_end - input_buf
    call readline               ; fills buffer, NUL-terminated

    mov esi, input_buf
    mov edi, cmd_help
    call strcmp
    jz .show_help

    mov esi, input_buf
    mov edi, cmd_halt
    call strcmp
    jz .halt

    mov esi, msg_unknown
    call puts
    jmp .shell

.show_help:
    mov esi, msg_help
    call puts
    jmp .shell

.halt:
    cli
    hlt
    jmp .halt

; ------------------------------------------------------------------
; VGA text output (no BIOS)
; ------------------------------------------------------------------

section .text

; Globals for cursor (x,y)
cursor_x dd 0
cursor_y dd 0

vga_clear:
    push eax
    push edi
    mov edi, VGA_MEM
    mov eax, ((' ' | (WHITE_ON_BLACK << 8)) | ((' ' | (WHITE_ON_BLACK << 8)) << 16))
    mov ecx, (VGA_COLS * VGA_ROWS) / 2
    rep stosd
    mov dword [cursor_x], 0
    mov dword [cursor_y], 0
    pop edi
    pop eax
    ret

newline:
    ; x=0; y++
    mov dword [cursor_x], 0
    mov eax, [cursor_y]
    inc eax
    mov [cursor_y], eax
    call maybe_scroll
    ret

maybe_scroll:
    ; if y < 25: return
    mov eax, [cursor_y]
    cmp eax, VGA_ROWS
    jl .done

    ; scroll up by one line
    ; copy rows 1..24 to 0..23
    push esi
    push edi
    push ecx
    mov esi, VGA_MEM + (VGA_COLS * 2)          ; src = row 1
    mov edi, VGA_MEM                           ; dst = row 0
    mov ecx, VGA_COLS * (VGA_ROWS - 1)
.copy:
    mov ax, [esi]
    mov [edi], ax
    add esi, 2
    add edi, 2
    loop .copy

    ; clear last line
    mov ecx, VGA_COLS
    mov ax, ' ' | (WHITE_ON_BLACK << 8)
.clear_last:
    mov [edi], ax
    add edi, 2
    loop .clear_last

    ; set y = 24
    mov dword [cursor_y], VGA_ROWS - 1
    pop ecx
    pop edi
    pop esi
.done:
    ret

putc:
    ; AL = ASCII (handles '\n' and '\r' and backspace)
    cmp al, 0x0A         ; '\n'
    je .is_lf
    cmp al, 0x0D         ; '\r'
    je .is_cr
    cmp al, 0x08         ; backspace
    je .is_bs

    ; write char at (x,y)
    push eax
    push ebx
    push edi

    mov ebx, [cursor_y]
    imul ebx, VGA_COLS
    add ebx, [cursor_x]
    shl ebx, 1                    ; 2 bytes per cell
    mov edi, VGA_MEM
    add edi, ebx
    mov ah, WHITE_ON_BLACK
    mov [edi], ax                 ; char in AL, attr in AH

    ; advance cursor x
    mov ebx, [cursor_x]
    inc ebx
    mov [cursor_x], ebx
    cmp ebx, VGA_COLS
    jl .done_char
    ; wrap to next line
    mov dword [cursor_x], 0
    mov ebx, [cursor_y]
    inc ebx
    mov [cursor_y], ebx
    call maybe_scroll

.done_char:
    pop edi
    pop ebx
    pop eax
    ret

.is_lf:
    ; line feed -> y++
    mov eax, [cursor_y]
    inc eax
    mov [cursor_y], eax
    call maybe_scroll
    ret

.is_cr:
    ; carriage return -> x=0
    mov dword [cursor_x], 0
    ret

.is_bs:
    ; backspace: move x left, print space, move back
    mov eax, [cursor_x]
    test eax, eax
    jz .bs_done
    dec eax
    mov [cursor_x], eax
    mov al, ' '
    call putc
    ; move back again
    mov eax, [cursor_x]
    dec eax
    mov [cursor_x], eax
.bs_done:
    ret

puts:
    ; ESI -> zero-terminated string
    push eax
.next:
    lodsb
    test al, al
    jz .done
    call putc
    jmp .next
.done:
    pop eax
    ret

; ------------------------------------------------------------------
; Keyboard (polling, no interrupts)
; ------------------------------------------------------------------
; getch: returns AL = ASCII (basic US keymap), blocks
; Uses a minimal scancode -> ascii map for letters, digits, space, enter, backspace.

getch:
    ; wait for output buffer full (bit0 of 0x64)
.wait:
    in al, 0x64
    test al, 1
    jz .wait
    in al, 0x60              ; scancode
    ; ignore break codes (>= 0x80)
    test al, 0x80
    jnz getch                ; skip releases

    push eax
    movzx eax, al
    cmp al, 0x1C             ; Enter
    je .is_enter
    cmp al, 0x0E             ; Backspace
    je .is_backspace
    cmp al, 0x39             ; Space
    je .is_space

    ; letters (unshifted)
    mov edx, scancode_to_ascii_len
    cmp eax, edx
    jae .unknown
    mov al, [scancode_to_ascii + eax]
    cmp al, 0
    je .unknown
    jmp .ret_ascii

.is_enter:
    mov al, 0x0A
    jmp .ret_ascii
.is_backspace:
    mov al, 0x08
    jmp .ret_ascii
.is_space:
    mov al, ' '
    jmp .ret_ascii
.unknown:
    ; ignore unknown key, try again
    pop eax
    jmp getch
.ret_ascii:
    pop eax
    ret

; read a line into EDI (buffer), up to ECX bytes, NUL-terminated
; echoes input, handles backspace and enter
readline:
    push eax
    push ebx
    push ecx
    push edi

    mov ebx, 0                ; count

.rl_loop:
    call getch
    cmp al, 0x0A
    je .finish
    cmp al, 0x08
    je .backspace

    ; normal char
    cmp ebx, ecx
    jae .rl_loop              ; buffer full, ignore
    mov [edi + ebx], al
    inc ebx
    call putc
    jmp .rl_loop

.backspace:
    test ebx, ebx
    jz .rl_loop
    dec ebx
    ; echo handled by putc('\b')
    mov al, 0x08
    call putc
    jmp .rl_loop

.finish:
    ; echo CRLF
    mov al, 0x0D
    call putc
    mov al, 0x0A
    call putc
    ; NUL terminate
    mov byte [edi + ebx], 0

    pop edi
    pop ecx
    pop ebx
    pop eax
    ret

; strcmp: ESI vs EDI, zero-terminated; sets ZF if equal
strcmp:
    push eax
.sloop:
    lodsb
    mov ah, [edi]
    inc edi
    cmp al, ah
    jne .noteq
    test al, al
    jnz .sloop
    ; reached both zeros -> equal
    pop eax
    xor eax, eax
    ret
.noteq:
    pop eax
    mov eax, 1
    ret

; ------------------------------------------------------------------
; Data
; ------------------------------------------------------------------
section .data

msg_hello     db 'Hello from 32-bit kernel! Type "help" or "halt".', 0x0D, 0x0A, 0
prompt        db '> ', 0
msg_help      db 'Commands:', 0x0D,0x0A, \
                 '  help - show this message', 0x0D,0x0A, \
                 '  halt - stop the CPU', 0x0D,0x0A, 0
msg_unknown   db 'Unknown command.', 0x0D, 0x0A, 0

cmd_help      db 'help', 0
cmd_halt      db 'halt', 0

input_buf     times 128 db 0
input_buf_end:

; Minimal US layout scancode->ascii (make codes) for 0..0x58 (only some filled)
; index by scancode; 0 means unsupported.
scancode_to_ascii:
    ; 0x00..0x0F
    db 0,  27, '1','2','3','4','5','6','7','8','9','0','-','=', 0x08, 0
    ; 0x10..0x1F
    db 'q','w','e','r','t','y','u','i','o','p','[',']', 0,  0,  'a','s'
    ; 0x20..0x2F
    db 'd','f','g','h','j','k','l',';',''' ,'`', 0,  '\\','z','x','c','v'
    ; 0x30..0x3F
    db 'b','n','m',',','.','/', 0,    '*', 0,   ' ', 0,    0,    0,  0,  0,  0
    ; 0x40..0x4F
    db 0,  0,  0,   0,   0,   0,  0,   0,   0,   0,  0,    0,    0,  0,  0,  0
    ; 0x50..0x58
    db 0,  0,  0,   0,   0,   0,  0,   0,   0
scancode_to_ascii_len equ $ - scancode_to_ascii