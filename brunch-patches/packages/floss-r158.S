# X1607CA / 8087:0026 / Floss R158 only. Build-time source for patch 72.
# This is a replacement for two unsupported Linux audio HAL operations.
# Original function entry, stack protection, reporting and exits are preserved.
.intel_syntax noprefix
.text
caps:
# This exact kernel and controller have no 0x0100 codec query.
# Use their tested USB software formats at adapter initialization.
# The job verifies both module versions, HCI index and hardware.
.set cache_push, caps + (0xaba4a6-0xab8d12)
.set close_mgmt, caps + (0xab932a-0xab8d12)
    test r14d,r14d
    jne close_mgmt
# Cache CVSD and transparent mSBC only. No controller-DSP offload.
# Keep peer negotiation and selection in Floss.
    lea rdi,[rbp-0x70]
    mov QWORD PTR [rdi],1
    mov QWORD PTR [rdi+8],0
    mov QWORD PTR [rdi+16],0
    call cache_push
    lea rdi,[rbp-0x70]
    mov QWORD PTR [rdi],2
    mov QWORD PTR [rdi+8],0
    mov QWORD PTR [rdi+16],60
    call cache_push
    jmp close_mgmt
.org 0x100,0x90
notify:
# The stock code has already translated the negotiated speech codec.
# Use the Linux btusb driver command Set USB Interface in place of the
# unavailable ChromeOS notification. Only HCI 0 of this daemon.
.set failed,notify+(0xaba2b5-0xaba0c1)
.set accepted,notify+(0xaba37d-0xaba0c1)
    test r12d,r12d
    jne failed
    xor edx,edx
    cmp BYTE PTR [rbp-0x4a4],0
    je prepare
    mov dl,2
    cmp al,1
    je prepare
    cmp al,2
    jne failed
    mov dl,6
prepare:
# HCI_DRV_PKT, opcode 0x0401, length 1, alternate setting (0, 2, 6).
    mov DWORD PTR [rbp-0x460],0x010401f1
    mov BYTE PTR [rbp-0x45c],0
    mov BYTE PTR [rbp-0x45b],dl
# Select our own HCI USER socket. Pin the descriptor before checking
# the address, so concurrent descriptor recycling cannot redirect writes.
    mov r13d,3
next_fd:
    mov eax,72                   # fcntl(F_DUPFD_CLOEXEC)
    mov edi,r13d
    mov esi,1030
    mov edx,3
    syscall
    test eax,eax
    js advance
    mov r15d,eax
    mov DWORD PTR [rbp-0x420],8
    mov edi,r15d
    lea rsi,[rbp-0x418]
    lea rdx,[rbp-0x420]
    mov eax,51                   # getsockname
    syscall
    test eax,eax
    jnz skip
    cmp DWORD PTR [rbp-0x420],6
    jne skip
    cmp DWORD PTR [rbp-0x418],31 # AF_BLUETOOTH, hci0
    jne skip
    cmp WORD PTR [rbp-0x414],1   # HCI_CHANNEL_USER
    jne skip
    mov edi,r15d
    lea rsi,[rbp-0x460]
    mov edx,6
    mov eax,1                    # write
    syscall
    mov r13d,eax
    mov edi,r15d
    mov eax,3                    # close duplicate
    syscall
    lea rax,[rbp-0x460]          # original HAL log argument array
    cmp r13d,6
    mov r13,rax                  # preserve flags and restore log pointer
    je accepted
    jmp failed
skip:
    mov edi,r15d
    mov eax,3
    syscall
advance:
    inc r13d
    cmp r13d,256
    jb next_fd
    jmp failed
