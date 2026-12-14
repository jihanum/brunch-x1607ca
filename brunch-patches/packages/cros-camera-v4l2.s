.intel_syntax noprefix
.section .text
image:
    .ascii "\177ELF"
    .byte 2,1,1
    .zero 9
    .short 2,62
    .long 1
    .quad 0x400000+(_start-image),64,0
    .long 0
    .short 64,56,1,0,0,0
    .long 1,5
    .quad 0,0x400000,0x400000,end_image-image,end_image-image,4096

.macro jl32 target
    .byte 0x0f,0x8c
    .long \target - . - 4
.endm
.macro jne32 target
    .byte 0x0f,0x85
    .long \target - . - 4
.endm
.macro js32 target
    .byte 0x0f,0x88
    .long \target - . - 4
.endm
.macro je32 target
    .byte 0x0f,0x84
    .long \target - . - 4
.endm
.macro jg32 target
    .byte 0x0f,0x8f
    .long \target - . - 4
.endm
.macro jmp32 target
    .byte 0xe9
    .long \target - . - 4
.endm
.macro jge32 target
    .byte 0x0f,0x8d
    .long \target - . - 4
.endm
.macro jle32 target
    .byte 0x0f,0x8e
    .long \target - . - 4
.endm
.macro jns32 target
    .byte 0x0f,0x89
    .long \target - . - 4
.endm

_start:
    mov rbp, rsp
    mov rbx, QWORD PTR [rbp]
    cmp rbx, 2
    jl32 Ld5
    mov r12, QWORD PTR [rbp + 16]
    mov rdi, r12
    lea rsi, [rip + L831]
    call L6b5
    test rax, rax
    jne32 Lea
    mov rdi, r12
    lea rsi, [rip + L837]
    call L6b5
    test rax, rax
    jne32 L2d0
    mov rdi, r12
    lea rsi, [rip + L83b]
    call L6b5
    test rax, rax
    jne32 L448

Ld5:
    mov edi, 0x1
    mov eax, 0x3c
    syscall

Le1:
    xor edi, edi
    mov eax, 0x3c
    syscall

Lea:
    cmp rbx, 3
    jl32 Ld5
    mov rdi, -100
    mov rsi, QWORD PTR [rbp + 24]
    mov edx, 0x800
    xor r10d, r10d
    mov eax, 0x101
    syscall
    test rax, rax
    js32 Ld5
    mov r12, rax
    sub rsp, 0x100
    mov r13d, 0x80000000

L127:
    mov rdi, rsp
    xor eax, eax
    mov ecx, 0x44
    rep stosb
    mov DWORD PTR [rsp], r13d
    mov rdi, r12
    mov esi, 0xc0445624
    mov rdx, rsp
    mov eax, 0x10
    syscall
    test rax, rax
    js32 L2ba
    mov r14d, DWORD PTR [rsp]
    mov r13d, r14d
    or r13d, 0x80000000
    mov eax, DWORD PTR [rsp + 4]
    cmp eax, 6
    je32 L127
    mov eax, DWORD PTR [rsp + 56]
    .byte 0xf7,0xc0
    .long 1
    jne32 L127
    lea r15, [rsp + 96]
    mov rdi, r15
    mov esi, r14d
    call L791
    mov BYTE PTR [rax], 124
    inc rax
    mov rdi, rax
    movsxd rsi, DWORD PTR [rsp + 40]
    call L77f
    mov BYTE PTR [rax], 124
    inc rax
    mov rdi, rax
    movsxd rsi, DWORD PTR [rsp + 44]
    call L77f
    mov BYTE PTR [rax], 124
    inc rax
    movsxd rsi, DWORD PTR [rsp + 48]
    cmp rsi, 0
    jg32 L1cd
    mov esi, 0x1
L1cd:
    mov rdi, rax
    call L77f
    mov BYTE PTR [rax], 124
    inc rax
    mov rdi, rax
    movsxd rsi, DWORD PTR [rsp + 52]
    call L77f
    mov BYTE PTR [rax], 124
    inc rax
    mov rdi, rax
    mov esi, DWORD PTR [rsp + 56]
    call L791
    mov BYTE PTR [rax], 124
    inc rax
    mov rbx, rax
    mov DWORD PTR [rsp + 80], r14d
    mov DWORD PTR [rsp + 84], 0
    mov rdi, r12
    mov esi, 0xc008561b
    lea rdx, [rsp + 80]
    mov eax, 0x10

    syscall
    test rax, rax
    js32 L23f
    mov rdi, rbx
    movsxd rsi, DWORD PTR [rsp + 84]
    call L77f
    jmp32 L252
L23f:
    mov BYTE PTR [rbx], 78
    mov BYTE PTR [rbx + 1], 111
    mov BYTE PTR [rbx + 2], 110
    mov BYTE PTR [rbx + 3], 101
    lea rax, [rbx + 4]
L252:
    mov BYTE PTR [rax], 124
    inc rax
    xor ecx, ecx

L25a:
    cmp ecx, 32
    jge32 L29c
    movzx edx, BYTE PTR [rsp + rcx + 8]
    test edx, edx
    je32 L29c
    cmp edx, 32
    jl32 L28b
    cmp edx, 127
    jge32 L28b
    cmp edx, 124
    jne32 L290
L28b:
    mov edx, 0x20
L290:
    mov BYTE PTR [rax], dl
    inc rax
    inc ecx
    jmp32 L25a
L29c:
    mov BYTE PTR [rax], 10
    inc rax
    mov rdx, rax
    sub rdx, r15
    mov edi, 0x1
    mov rsi, r15
    call L7d8
    jmp32 L127
L2ba:
    add rsp, 0x100
    mov rdi, r12
    mov eax, 0x3
    syscall
    jmp32 Le1

L2d0:
    cmp rbx, 5
    jl32 Ld5
    mov rdi, -100
    mov rsi, QWORD PTR [rbp + 24]
    mov edx, 0x800
    xor r10d, r10d
    mov eax, 0x101
    syscall
    test rax, rax
    js32 L43c
    mov r12, rax
    sub rsp, 96
    mov r13, 3
L30b:
    lea rax, [r13 + 1]
    cmp rax, rbx
    jge32 L429
    mov rdi, QWORD PTR [rbp + r13*8 + 8]
    call L709
    test rdx, rdx
    je32 L420
    mov r14, rax
    mov rdi, QWORD PTR [rbp + r13*8 + 16]
    call L709
    test rdx, rdx
    je32 L420
    mov r15, rax
    mov DWORD PTR [rsp], r14d
    mov DWORD PTR [rsp + 4], r15d
    mov rdi, r12
    mov esi, 0xc008561c
    mov rdx, rsp
    mov eax, 0x10

    syscall
    test rax, rax
    js32 L3d0
    mov DWORD PTR [rsp], r14d
    mov DWORD PTR [rsp + 4], r15d
    mov rdi, r12
    mov esi, 0xc008561b
    mov rdx, rsp
    mov eax, 0x10

    syscall
    lea rdi, [rsp + 16]
    mov esi, r14d
    call L791
    mov BYTE PTR [rax], 124
    mov BYTE PTR [rax + 1], 79
    mov BYTE PTR [rax + 2], 75
    mov BYTE PTR [rax + 3], 124
    add rax, 4
    mov rdi, rax
    movsxd rsi, DWORD PTR [rsp + 4]
    call L77f
    mov BYTE PTR [rax], 10
    inc rax
    lea rsi, [rsp + 16]
    mov rdx, rax
    sub rdx, rsi
    mov edi, 0x1
    call L7d8
    jmp32 L420
L3d0:
    neg rax
    mov r15, rax
    lea rdi, [rsp + 16]
    mov esi, r14d
    call L791
    mov BYTE PTR [rax], 124
    mov BYTE PTR [rax + 1], 69
    mov BYTE PTR [rax + 2], 82
    mov BYTE PTR [rax + 3], 82
    mov BYTE PTR [rax + 4], 124
    add rax, 5
    mov rdi, rax
    mov rsi, r15
    call L791
    mov BYTE PTR [rax], 10
    inc rax
    lea rsi, [rsp + 16]
    mov rdx, rax
    sub rdx, rsi
    mov edi, 0x1
    call L7d8
L420:
    add r13, 2
    jmp32 L30b
L429:
    add rsp, 96
    mov rdi, r12
    mov eax, 0x3
    syscall
    jmp32 Le1
L43c:
    mov edi, 0x2
    mov eax, 0x3c
    syscall

L448:
    cmp rbx, 3
    jl32 Ld5
    mov edi, 0x80000
    mov eax, 0x126
    syscall
    test rax, rax
    js32 Ld5
    mov r12, rax
    sub rsp, 0x1030
    mov rdi, r12
    lea rsi, [rip + L843]
    mov edx, 0x300
    mov eax, 0xfe
    syscall
    mov QWORD PTR [rsp + 4096], rax
    mov rdi, r12
    lea rsi, [rip + L848]
    mov edx, 0x38a
    mov eax, 0xfe
    syscall
    mov QWORD PTR [rsp + 4104], rax
    mov rdi, r12
    lea rsi, [rip + L84d]
    mov edx, 0x38a
    mov eax, 0xfe
    syscall
    mov QWORD PTR [rsp + 4112], rax
    mov rdi, r12
    mov rsi, QWORD PTR [rbp + 24]
    mov edx, 0x38a
    mov eax, 0xfe
    syscall
    mov QWORD PTR [rsp + 4120], rax
    mov r13, 3
L4ed:
    cmp r13, rbx
    jge32 L512
    mov rdi, r12
    mov rsi, QWORD PTR [rbp + r13*8 + 8]
    mov edx, 0x420
    mov eax, 0xfe
    syscall
    inc r13
    jmp32 L4ed

L512:
    mov rdi, r12
    mov rsi, rsp
    mov edx, 0x1000
    xor eax, eax
    syscall
    cmp rax, -4
    je32 L512
    cmp rax, 0
    jle32 L69f
    mov r13, rax
    xor r14d, r14d
    xor r15d, r15d
L53e:
    lea rax, [r14 + 16]
    cmp rax, r13
    jg32 L63d
    movsxd rcx, DWORD PTR [rsp + r14]
    mov edx, DWORD PTR [rsp + r14 + 4]
    mov eax, DWORD PTR [rsp + r14 + 12]
    lea r8, [r14 + 16]
    add r8, rax
    cmp r8, r13
    jg32 L63d
    lea r9, [rsp + r14 + 16]
    mov r14, r8
    cmp rcx, QWORD PTR [rsp + 4096]
    je32 L5d3
    cmp rcx, QWORD PTR [rsp + 4104]
    je32 L5fc
    cmp rcx, QWORD PTR [rsp + 4112]
    je32 L5fc
    cmp rcx, QWORD PTR [rsp + 4120]
    je32 L5fc
    test edx, 0x400
    je32 L5be
    or r15d, 1
    jmp32 L53e
L5be:
    test edx, 0x20
    je32 L53e
    or r15d, 2
    jmp32 L53e
L5d3:
    test eax, eax
    je32 L53e
    mov rdi, r9
    lea rsi, [rip + L852]
    call L6df
    test rax, rax
    je32 L53e
    or r15d, 1
    jmp32 L53e
L5fc:
    test eax, eax
    je32 L53e
    mov rdi, r9
    lea rsi, [rip + L858]
    call L6b5
    test rax, rax
    jne32 L634
    mov rdi, r9
    lea rsi, [rip + L86d]
    call L6b5
    test rax, rax
    je32 L53e
L634:
    or r15d, 1
    jmp32 L53e

L63d:
    test r15d, 0x1
    je32 L66e
    mov edi, 0x1
    lea rsi, [rip + L88c]
    mov edx, 0x7
    call L7d8
    test rax, rax
    js32 L69f
    jmp32 L512
L66e:
    test r15d, 0x2
    je32 L512
    mov edi, 0x1
    lea rsi, [rip + L893]
    mov edx, 0x5
    call L7d8
    test rax, rax
    js32 L69f
    jmp32 L512
L69f:
    add rsp, 0x1030
    mov rdi, r12
    mov eax, 0x3
    syscall
    jmp32 Ld5

L6b5:
    movzx eax, BYTE PTR [rdi]
    movzx ecx, BYTE PTR [rsi]
    cmp eax, ecx
    jne32 L6dc
    test eax, eax
    je32 L6d6
    inc rdi
    inc rsi
    jmp32 L6b5
L6d6:
    mov eax, 0x1
    ret
L6dc:
    xor eax, eax
    ret

L6df:
    movzx ecx, BYTE PTR [rsi]
    test ecx, ecx
    je32 L700
    movzx eax, BYTE PTR [rdi]
    cmp eax, ecx
    jne32 L706
    inc rdi
    inc rsi
    jmp32 L6df
L700:
    mov eax, 0x1
    ret
L706:
    xor eax, eax
    ret

L709:
    xor eax, eax
    xor r8d, r8d
    movzx ecx, BYTE PTR [rdi]
    test ecx, ecx
    je32 L77a
    cmp ecx, 45
    jne32 L736
    mov r8d, 0x1
    inc rdi
    movzx ecx, BYTE PTR [rdi]
    test ecx, ecx
    je32 L77a
L736:
    movzx ecx, BYTE PTR [rdi]
    test ecx, ecx
    je32 L768
    cmp ecx, 48
    jl32 L77a
    cmp ecx, 57
    jg32 L77a
    sub ecx, 48
    .byte 0x48,0x69,0xc0
    .long 10
    add rax, rcx
    inc rdi
    jmp32 L736
L768:
    test r8d, r8d
    je32 L774
    neg rax
L774:
    mov edx, 0x1
    ret
L77a:
    xor eax, eax
    xor edx, edx
    ret

L77f:
    test rsi, rsi
    jns32 L791
    mov BYTE PTR [rdi], 45
    inc rdi
    neg rsi

L791:
    sub rsp, 32
    xor r8d, r8d
    mov rax, rsi
    mov rcx, 10
L7a2:
    xor edx, edx
    div rcx
    add edx, 48
    mov BYTE PTR [rsp + r8], dl
    inc r8
    test rax, rax
    jne32 L7a2
L7ba:
    dec r8
    movzx edx, BYTE PTR [rsp + r8]
    mov BYTE PTR [rdi], dl
    inc rdi
    test r8, r8
    jne32 L7ba
    add rsp, 32
    mov rax, rdi
    ret

L7d8:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12, rsi
    mov r13, rdx
L7e5:
    test r13, r13
    je32 L81c
    mov edi, ebx
    mov rsi, r12
    mov rdx, r13
    mov eax, 0x1
    syscall
    cmp rax, -4
    je32 L7e5
    cmp rax, 0
    jle32 L824
    add r12, rax
    sub r13, rax
    jmp32 L7e5
L81c:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
L824:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    ret
L831: .asciz "query"
L837: .asciz "set"
L83b: .asciz "monitor"
L843: .asciz "/dev"
L848: .asciz "/etc"
L84d: .asciz "/run"
L852: .asciz "video"
L858: .asciz "camera-controls.conf"
L86d: .asciz "cros-camera-ctrl.override.conf"
L88c: .ascii "RESCAN\n"
L893: .ascii "OPEN\n"
end_image:
