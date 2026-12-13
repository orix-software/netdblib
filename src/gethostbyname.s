.include "telestrat.inc"
.include "SDK_memory.mac"

; ch395.inc is only needed by socket.inc (SOCK_* = CH395_PROTO_TYPE_* constants)
.include "ch395.inc"
.include "socket.inc"
.include "socket.mac"

.include "netdb.inc"

.macpack longbranch

; ROM compatibility : gethostbyname never writes into its own code/data. Everything that is
; modified during a call is in a context allocated with XMALLOC (netdb_ctx), or in a few bytes
; of zero page (segment ZEROPAGE). The only static data written are the results of gethostbyname
; (netdb_h_addr, netdb_dns_used, netdb_h_name) : from a ROM, use gethostbyname_r, which writes
; the results into a buffer given by the caller.

DNS_HEADER_LENGTH   = 12
DNS_MAX_NAME_LENGTH = 42   ; The QNAME of a name of 42 chars is 44 bytes
DNS_BUFFER_SIZE     = 512  ; Receive buffer : max size of a DNS answer over UDP
DNS_TYPE_A          = 1
DNS_CLASS_IN        = 1
DNS_RCODE_SERVFAIL  = 2
DNS_RCODE_NXDOMAIN  = 3
DNS_PORT            = 53
DNS_MAX_JUMPS       = 16   ; Max compression pointers followed while decoding a name
DNS_QUERY_SIZE      = DNS_HEADER_LENGTH + DNS_MAX_NAME_LENGTH + 2 + 4 ; Header, QNAME, QTYPE, QCLASS
RECV_OK             = 0    ; EOK returned in A by RECV

VIA_T1CL            = $0304 ; VIA timers : used to build the ID of the query
VIA_T2CL            = $0308

; Kernel call KERNEL_GET_NETWORK_INFO (XBANK, see kernel src/include/network.inc)
; Returns in A/Y a buffer (XMALLOC, to free with XFREE) : ip (4), gateway (4), netmask (4), dns1 (4), dns2 (4)
KERNEL_GET_NETWORK_INFO   = $0D
KERNEL_NETWORK_INFO_OK    = $00
NETWORK_INFO_DNS1         = 12 ; Offset of DNS 1 in the buffer
NETWORK_INFO_DNS2         = 16 ; Offset of DNS 2 in the buffer

; Context allocated by gethostbyname (one XMALLOC, freed before returning)
; The first NETDB_RESULT_SIZE bytes have the layout of the result (netdb.inc), they are copied
; into the result buffer at the end of the call.
CTX_ADDR            = NETDB_RESULT_ADDR      ; 4 bytes : IP found
CTX_DNS             = NETDB_RESULT_DNS       ; 4 bytes : DNS server used
CTX_NAME            = NETDB_RESULT_NAME      ; NETDB_H_NAME_SIZE bytes : name of the A record
CTX_SOCKET          = NETDB_RESULT_SIZE      ; 1 byte  : socket id
CTX_QUERY_LENGTH    = CTX_SOCKET + 1         ; 2 bytes
CTX_RECV_LENGTH     = CTX_QUERY_LENGTH + 2   ; 2 bytes
CTX_RESULT_PTR      = CTX_RECV_LENGTH + 2    ; 2 bytes : where the result is copied
CTX_QUERY           = CTX_RESULT_PTR + 2     ; DNS_QUERY_SIZE bytes : query sent
CTX_BUFFER          = CTX_QUERY + DNS_QUERY_SIZE ; DNS_BUFFER_SIZE bytes : answer received
CTX_SIZE            = CTX_BUFFER + DNS_BUFFER_SIZE

.assert CTX_QUERY + DNS_QUERY_SIZE <= 256, error, "netdb : the query must be reachable with (netdb_ctx),y"

.export gethostbyname
.export gethostbyname_r
.export dns1
.export netdb_dns_used
.export netdb_h_name
.export netdb_h_addr

; Zero page used while parsing the answer (no kernel call is done during parsing)
dns_ptr  := RES  ; Current position in the received packet
dns_end  := RESB ; First byte after the received packet
name_ptr := TR2  ; Read position while decoding a name (TR2 and TR3)

.pushseg
.zeropage
netdb_ctx:      .res 2 ; Ptr to the context (XMALLOC)
qdcount:        .res 2
ancount:        .res 2
rdlength:       .res 2
record_name:    .res 2
.popseg

.proc gethostbyname
    ;;@brief Resolve a host name into an IPv4 address with a DNS query (UDP, port 53), with the kernel sockets. The results are stored into netdb_h_addr, netdb_dns_used and netdb_h_name.
    ;;@inputA Low byte of the ptr to the name to resolve (null terminated string)
    ;;@inputX High byte of the ptr to the name to resolve
    ;;@modifyMEM_RES
    ;;@modifyMEM_RESB
    ;;@modifyMEM_TR0
    ;;@modifyMEM_TR1
    ;;@modifyMEM_TR2
    ;;@modifyMEM_TR3
    ;;@modifyMEM_TR4
    ;;@modifyMEM_TR5
    ;;@modifyMEM_TR6
    ;;@modifyMEM_TR7
    ;;@returnsA First byte of the IP, or 0 if an error occurred
    ;;@returnsY Second byte of the IP
    ;;@returnsX Third byte of the IP, or the error code if A = 0
    ;;@returnsMEM_TR0 Third byte of the IP
    ;;@returnsMEM_TR1 Fourth byte of the IP
    ;;@note The 4 bytes of the IP are also in netdb_h_addr (network order). netdb_h_name contains the name of the A record (canonical name, after the CNAME), decoded with the DNS name compression (RFC 1035 4.1.4).
    ;;@note DNS server : dns1 (4 bytes, network order) if a program wrote an IP there, else the DNS 1 (or DNS 2) given by the DHCP, read in the kernel (KERNEL_GET_NETWORK_INFO), else 8.8.8.8. The server used is in netdb_dns_used.
    ;;@note From a ROM, netdb_h_addr, netdb_dns_used and netdb_h_name can't be written : use gethostbyname_r.
    ;;@note The network must be started (netchk) before the call.
    ;;@failure A = 0 and X contains NETDB_xxx (netdb.inc) or a socket error (socket.inc)

    pha
    lda     #<netdb_h_addr ; Static result : netdb_h_addr, netdb_dns_used, netdb_h_name
    sta     RESB
    lda     #>netdb_h_addr
    sta     RESB + 1
    pla
    jmp     gethostbyname_r
.endproc

.proc gethostbyname_r
    ;;@brief Resolve a host name into an IPv4 address with a DNS query (UDP, port 53), with the kernel sockets. The results are written into a buffer given by the caller : this function can be used from a ROM.
    ;;@inputA Low byte of the ptr to the name to resolve (null terminated string)
    ;;@inputX High byte of the ptr to the name to resolve
    ;;@inputMEM_RESB Ptr to the result buffer (NETDB_RESULT_SIZE bytes, see netdb.inc) : IP (NETDB_RESULT_ADDR), DNS server used (NETDB_RESULT_DNS), name of the A record (NETDB_RESULT_NAME). 0 (NULL) : no result buffer, only the IP in the registers
    ;;@modifyMEM_RES
    ;;@modifyMEM_RESB
    ;;@modifyMEM_TR0
    ;;@modifyMEM_TR1
    ;;@modifyMEM_TR2
    ;;@modifyMEM_TR3
    ;;@modifyMEM_TR4
    ;;@modifyMEM_TR5
    ;;@modifyMEM_TR6
    ;;@modifyMEM_TR7
    ;;@returnsA First byte of the IP, or 0 if an error occurred
    ;;@returnsY Second byte of the IP
    ;;@returnsX Third byte of the IP, or the error code if A = 0
    ;;@returnsMEM_TR0 Third byte of the IP
    ;;@returnsMEM_TR1 Fourth byte of the IP
    ;;@note The result buffer is written when the DNS server is chosen (even if the query fails after) : on error, the IP is 0.0.0.0 and the name is empty. It's not written if the name is invalid or if XMALLOC fails.
    ;;@note DNS server : dns1 if it's not 0.0.0.0, else the DNS 1 (or DNS 2) of the kernel (DHCP), else 8.8.8.8.
    ;;@note Uses a context of about 650 bytes allocated with XMALLOC during the call, and 10 bytes of zero page (segment ZEROPAGE).
    ;;@note The network must be started (netchk) before the call.
    ;;@failure A = 0 and X contains NETDB_xxx (netdb.inc) or a socket error (socket.inc)

    sta     RES
    stx     RES + 1

    ; Check the length of the name
    ldy     #$00

strlen:
    lda     (RES),y
    beq     check_empty_name
    iny
    cpy     #DNS_MAX_NAME_LENGTH + 1
    bne     strlen

name_error:
    ldx     #NETDB_NO_RECOVERY
    lda     #$00
    rts

check_empty_name:
    cpy     #$00
    beq     name_error

    ; Keep the name and the result ptr : XMALLOC can modify RES and RESB
    lda     RES
    pha
    lda     RES + 1
    pha
    lda     RESB
    pha
    lda     RESB + 1
    pha

    malloc  #CTX_SIZE
    sta     netdb_ctx
    sty     netdb_ctx + 1
    ora     netdb_ctx + 1
    bne     malloc_ok

    pla
    pla
    pla
    pla
    ldx     #NETDB_NO_MEMORY
    lda     #$00
    rts

malloc_ok:
    ; Result ptr into the context
    ldy     #CTX_RESULT_PTR + 1
    pla
    sta     (netdb_ctx),y
    dey
    pla
    sta     (netdb_ctx),y

    ; RES = name
    pla
    sta     RES + 1
    pla
    sta     RES

    ; Result : IP 0.0.0.0, no DNS, empty name
    lda     #$00
    ldy     #NETDB_RESULT_SIZE - 1

clear_result:
    sta     (netdb_ctx),y
    dey
    bpl     clear_result

    ; Header of the query
    ldx     #$00
    ldy     #CTX_QUERY

copy_header:
    lda     dns_header,x
    sta     (netdb_ctx),y
    iny
    inx
    cpx     #DNS_HEADER_LENGTH
    bne     copy_header

    ; New ID for each query (VIA timers)
    ldy     #CTX_QUERY
    lda     VIA_T1CL
    sta     (netdb_ctx),y
    iny
    lda     VIA_T2CL
    sta     (netdb_ctx),y

    ; Build QNAME after the header : "www.oric.org" -> 3,"www",4,"oric",3,"org",0
    clc
    lda     netdb_ctx
    adc     #CTX_QUERY + DNS_HEADER_LENGTH
    sta     RESB
    lda     netdb_ctx + 1
    adc     #$00
    sta     RESB + 1

    ; Length of the query (TR4/TR5) : header + first length byte + end of QNAME, QTYPE, QCLASS
    lda     #DNS_HEADER_LENGTH + 1 + 5
    sta     TR4
    lda     #$00
    sta     TR5

restart_parse:
    ldy     #$00

parse_host:
    lda     (RES),y ; Get char
    beq     out_first ; If it's 0, then we are done
    cmp     #'.'
    beq     inc_res
    iny
    sta     (RESB),y
    inc     TR4 ; Inc for char
    jmp     parse_host

inc_res:
    ; Empty label ("..", ".oric.org") is not allowed
    cpy     #$00
    beq     name_error_free

    tya     ; Store length of the label
    ldy     #$00
    sta     (RESB),y

    tay
    iny
    tya

    pha

    clc
    adc     RES
    bcc     do_not_inc
    inc     RES + 1

do_not_inc:
    sta     RES

    pla
    clc
    adc     RESB
    bcc     do_not_inc_RESB
    inc     RESB + 1

do_not_inc_RESB:
    sta     RESB

    inc     TR4 ; Inc for length value
    jmp     restart_parse

name_error_free:
    ldx     #NETDB_NO_RECOVERY
    jmp     free_context_and_return_error

out_first:
    ; Empty last label ("oric.org.") is not allowed
    cpy     #$00
    beq     name_error_free

    ; Store the length of the last label
    tya
    ldy     #$00
    sta     (RESB),y
    tay

    iny
    lda     #$00 ; End of QNAME
    sta     (RESB),y

    iny
    sta     (RESB),y ; QTYPE = A

    iny
    lda     #DNS_TYPE_A
    sta     (RESB),y

    iny
    lda     #$00 ; QCLASS = IN
    sta     (RESB),y

    iny
    lda     #DNS_CLASS_IN
    sta     (RESB),y

    ; Store the length of the query
    ldy     #CTX_QUERY_LENGTH
    lda     TR4
    sta     (netdb_ctx),y
    iny
    lda     TR5
    sta     (netdb_ctx),y

    ; Choose the DNS server (dns1, kernel or 8.8.8.8) into the context
    jsr     dns_select_server

    ; UDP socket. A = socket id, or INVALID_SOCKET (network not started, no free socket)
    SOCKET  #AF_INET, #SOCK_DGRAM, #$00
    ldy     #CTX_SOCKET
    sta     (netdb_ctx),y
    cmp     #INVALID_SOCKET
    bne     connect_socket

    ; The socket is not opened, only free the context
    ldx     #ENETDOWN
    jmp     free_context_and_return_error

connect_socket:
    ; UDP : connect only sets the destination IP and port (the kernel sets the source port)
    ; Same registers as the CONNECT macro (socket.mac) : TR0 = socket, RESB = port (high byte
    ; first), Y/X = ptr to the 4 bytes of the IP
    ldy     #CTX_SOCKET
    lda     (netdb_ctx),y
    sta     TR0

    lda     #>DNS_PORT
    sta     RESB
    lda     #<DNS_PORT
    sta     RESB + 1

    clc
    lda     netdb_ctx
    adc     #CTX_DNS
    tay
    lda     netdb_ctx + 1
    adc     #$00
    tax

    lda     #KERNEL_CONNECT_NETWORK
    BRK_TELEMON KERNEL_NETWORK_ROUTINES_NUMBER
    cmp     #$00
    beq     send_query

    ldx     #EHOSTUNREACH
    jmp     close_socket_and_return_error

send_query:
    ; Same registers as the SEND macro : TR0 = socket, RES = ptr to the query, Y/X = length
    ldy     #CTX_SOCKET
    lda     (netdb_ctx),y
    sta     TR0

    clc
    lda     netdb_ctx
    adc     #CTX_QUERY
    sta     RES
    lda     netdb_ctx + 1
    adc     #$00
    sta     RES + 1

    ldy     #CTX_QUERY_LENGTH + 1
    lda     (netdb_ctx),y
    tax
    dey
    lda     (netdb_ctx),y
    tay

    lda     #KERNEL_SEND_NETWORK
    BRK_TELEMON KERNEL_NETWORK_ROUTINES_NUMBER
    cmp     #$00
    beq     receive_answer

    ldx     #ENETDOWN
    jmp     close_socket_and_return_error

receive_answer:
    ; Same registers as the RECV macro : TR0 = socket, Y/X = ptr to the buffer
    ; Max length to receive : the kernel (krecv) reads it in TR3/TR4, RECV does not set it
    ldy     #CTX_SOCKET
    lda     (netdb_ctx),y
    sta     TR0

    lda     #<DNS_BUFFER_SIZE
    sta     TR3
    lda     #>DNS_BUFFER_SIZE
    sta     TR4

    clc
    lda     netdb_ctx
    adc     #<CTX_BUFFER
    tay
    lda     netdb_ctx + 1
    adc     #>CTX_BUFFER
    tax

    ; A = EOK if something had been received, Y = low length, X = high length
    lda     #KERNEL_RECV_NETWORK
    BRK_TELEMON KERNEL_NETWORK_ROUTINES_NUMBER
    cmp     #RECV_OK
    beq     store_length

    ldx     #ETIMEDOUT
    jmp     close_socket_and_return_error

store_length:
    tya
    pha
    txa
    ldy     #CTX_RECV_LENGTH + 1
    sta     (netdb_ctx),y
    dey
    pla
    sta     (netdb_ctx),y

    jsr     close_socket

    ; TR4/TR5 = length received, never more than the buffer
    ldy     #CTX_RECV_LENGTH
    lda     (netdb_ctx),y
    sta     TR4
    iny
    lda     (netdb_ctx),y
    sta     TR5

    lda     TR4
    cmp     #<(DNS_BUFFER_SIZE + 1)
    lda     TR5
    sbc     #>(DNS_BUFFER_SIZE + 1)
    bcc     parse_answer

    lda     #<DNS_BUFFER_SIZE
    sta     TR4
    lda     #>DNS_BUFFER_SIZE
    sta     TR5

; **********************************************************************
; Read the answer from the dns server
; **********************************************************************
; Header : ID (2), flags (2), QDCOUNT (2), ANCOUNT (2), NSCOUNT (2), ARCOUNT (2)
; Then QDCOUNT questions : QNAME, QTYPE (2), QCLASS (2)
; Then ANCOUNT resource records : NAME, TYPE (2), CLASS (2), TTL (4), RDLENGTH (2), RDATA
;
; A NAME is a list of labels ended by 0, or ended by a compression pointer :
; 2 bytes, the 2 high bits set (11xxxxxx xxxxxxxx), the 14 bits are the offset
; of the rest of the name in the packet. Ex : "c0 0c" = name at offset 12.
; A pointer always ends the name : dns_skip_name skips a name without following it,
; dns_read_name follows the pointers to decode the name of the A record.

parse_answer:
    ; dns_ptr = buffer, dns_end = buffer + length
    clc
    lda     netdb_ctx
    adc     #<CTX_BUFFER
    sta     dns_ptr
    lda     netdb_ctx + 1
    adc     #>CTX_BUFFER
    sta     dns_ptr + 1

    clc
    lda     dns_ptr
    adc     TR4
    sta     dns_end
    lda     dns_ptr + 1
    adc     TR5
    sta     dns_end + 1

    lda     #DNS_HEADER_LENGTH
    ldx     #$00
    jsr     dns_check_avail
    jcc     malformed

    ; Same ID as the query ?
    ldy     #CTX_QUERY
    lda     (netdb_ctx),y
    ldy     #$00
    cmp     (dns_ptr),y
    jne     malformed

    ldy     #CTX_QUERY + 1
    lda     (netdb_ctx),y
    ldy     #$01
    cmp     (dns_ptr),y
    jne     malformed

    ; QR bit must be set (answer)
    iny
    lda     (dns_ptr),y
    jpl     malformed

    ; RCODE
    iny
    lda     (dns_ptr),y
    and     #$0F
    beq     rcode_ok

    ldx     #NETDB_HOST_NOT_FOUND
    cmp     #DNS_RCODE_NXDOMAIN
    beq     return_dns_error

    ldx     #NETDB_TRY_AGAIN
    cmp     #DNS_RCODE_SERVFAIL
    beq     return_dns_error

    ldx     #NETDB_NO_RECOVERY

return_dns_error:
    jmp     free_context_and_return_error

rcode_ok:
    ; QDCOUNT (big endian)
    ldy     #$04
    lda     (dns_ptr),y
    sta     qdcount + 1
    iny
    lda     (dns_ptr),y
    sta     qdcount

    ; ANCOUNT (big endian)
    iny
    lda     (dns_ptr),y
    sta     ancount + 1
    iny
    lda     (dns_ptr),y
    sta     ancount

    lda     #DNS_HEADER_LENGTH
    ldx     #$00
    jsr     dns_advance

skip_questions:
    lda     qdcount
    ora     qdcount + 1
    beq     read_answers

    jsr     dns_skip_name
    jcc     malformed

    ; Skip QTYPE and QCLASS
    lda     #$04
    ldx     #$00
    jsr     dns_check_avail
    jcc     malformed

    lda     #$04
    ldx     #$00
    jsr     dns_advance

    ; qdcount--
    lda     qdcount
    bne     dec_qdcount_low
    dec     qdcount + 1

dec_qdcount_low:
    dec     qdcount
    jmp     skip_questions

read_answers:
    lda     ancount
    ora     ancount + 1
    jeq     no_data

    ; Keep the position of the name of the record
    lda     dns_ptr
    sta     record_name
    lda     dns_ptr + 1
    sta     record_name + 1

    jsr     dns_skip_name
    jcc     malformed

    ; TYPE (2), CLASS (2), TTL (4), RDLENGTH (2)
    lda     #10
    ldx     #$00
    jsr     dns_check_avail
    jcc     malformed

    ; RDLENGTH (big endian)
    ldy     #$08
    lda     (dns_ptr),y
    sta     rdlength + 1
    iny
    lda     (dns_ptr),y
    sta     rdlength

    ; TYPE = A ?
    ldy     #$00
    lda     (dns_ptr),y
    bne     next_answer
    iny
    lda     (dns_ptr),y
    cmp     #DNS_TYPE_A
    bne     next_answer

    ; CLASS = IN ?
    iny
    lda     (dns_ptr),y
    bne     next_answer
    iny
    lda     (dns_ptr),y
    cmp     #DNS_CLASS_IN
    bne     next_answer

    ; RDLENGTH = 4 ?
    lda     rdlength + 1
    bne     next_answer
    lda     rdlength
    cmp     #$04
    bne     next_answer

    ; Fixed part + 4 bytes of the IP
    lda     #10 + 4
    ldx     #$00
    jsr     dns_check_avail
    jcc     malformed

    ; IP (RDATA, offset 10) into the context
    ldx     #$00

copy_ip:
    txa
    clc
    adc     #10
    tay
    lda     (dns_ptr),y
    pha
    txa
    clc
    adc     #CTX_ADDR
    tay
    pla
    sta     (netdb_ctx),y
    inx
    cpx     #$04
    bne     copy_ip

    ; Decode the name of the record (it can use compression)
    lda     record_name
    sta     name_ptr
    lda     record_name + 1
    sta     name_ptr + 1
    jsr     dns_read_name

    jsr     copy_result

    ; Keep the IP on the stack : the context is freed
    ldy     #CTX_ADDR

push_ip:
    lda     (netdb_ctx),y
    pha
    iny
    cpy     #CTX_ADDR + 4
    bne     push_ip

    mfree   (netdb_ctx)

    pla
    sta     TR1 ; Fourth byte
    pla
    sta     TR0 ; Third byte
    pla
    tay         ; Second byte
    ldx     TR0
    pla         ; First byte
    rts

next_answer:
    ; Not an IPv4 address (CNAME...) : skip fixed part and RDATA
    lda     #10
    ldx     #$00
    jsr     dns_advance

    lda     rdlength
    ldx     rdlength + 1
    jsr     dns_check_avail
    jcc     malformed

    lda     rdlength
    ldx     rdlength + 1
    jsr     dns_advance

    ; ancount--
    lda     ancount
    bne     dec_ancount_low
    dec     ancount + 1

dec_ancount_low:
    dec     ancount
    jmp     read_answers

no_data:
    ldx     #NETDB_NO_DATA
    jmp     free_context_and_return_error

malformed:
    ldx     #NETDB_NO_RECOVERY
    jmp     free_context_and_return_error

close_socket_and_return_error:
    ; X = error code
    txa
    pha
    jsr     close_socket
    pla
    tax

free_context_and_return_error:
    ; X = error code. The result gets the DNS server used, IP 0.0.0.0 and an empty name
    txa
    pha
    jsr     copy_result
    mfree   (netdb_ctx)
    pla
    tax
    lda     #$00
    rts

close_socket:
    ; Same registers as the CLOSE_SOCKET macro : X = socket
    ldy     #CTX_SOCKET
    lda     (netdb_ctx),y
    tax
    lda     #KERNEL_SOCKET_CLOSE_NETWORK
    BRK_TELEMON KERNEL_NETWORK_ROUTINES_NUMBER
    rts

copy_result:
    ; Copy the first NETDB_RESULT_SIZE bytes of the context into the result buffer
    ldy     #CTX_RESULT_PTR
    lda     (netdb_ctx),y
    sta     RES
    iny
    lda     (netdb_ctx),y
    sta     RES + 1

    ora     RES ; NULL : the caller only wants the IP (registers)
    beq     @out

    ldy     #NETDB_RESULT_SIZE - 1

@loop:
    lda     (netdb_ctx),y
    sta     (RES),y
    dey
    bpl     @loop

@out:
    rts
.endproc

.proc dns_skip_name
    ;;@brief Skip an encoded name at dns_ptr, the name can end with a compression pointer.
    ;;@returnsC 1 if the name is skipped, 0 if the name is malformed or truncated

loop:
    lda     #$01
    ldx     #$00
    jsr     dns_check_avail
    bcc     fail

    ldy     #$00
    lda     (dns_ptr),y
    beq     end_of_name ; Root label : end of the name

    cmp     #$C0
    bcs     pointer     ; 11xxxxxx : compression pointer

    cmp     #$40
    bcs     fail        ; 01xxxxxx and 10xxxxxx are not used

    ; Label : length byte + length chars (A <= 63)
    clc
    adc     #$01
    pha
    ldx     #$00
    jsr     dns_check_avail
    pla
    bcc     fail

    ldx     #$00
    jsr     dns_advance
    jmp     loop

pointer:
    ; The pointer is 2 bytes and ends the name
    lda     #$02
    ldx     #$00
    jsr     dns_check_avail
    bcc     fail

    lda     #$02
    bne     skip_and_exit ; Always

end_of_name:
    lda     #$01

skip_and_exit:
    ldx     #$00
    jsr     dns_advance
    sec
    rts

fail:
    clc
    rts
.endproc

.proc dns_read_name
    ;;@brief Decode the name at name_ptr into the context ("www.oric.org", null terminated), following the compression pointers.
    ;;@inputMEM_TR2 Ptr (2 bytes, TR2 and TR3) to the encoded name in the packet
    ;;@modifyMEM_TR0 Length of the current label
    ;;@modifyMEM_TR1 High bits of a compression pointer
    ;;@modifyMEM_TR6 Length of the name
    ;;@modifyMEM_TR7 Number of compression pointers followed
    ;;@note A name longer than 63 chars is truncated. A malformed name stops the decoding (the name keeps what has been decoded).

    label_length := TR0
    offset_high  := TR1
    name_length  := TR6
    name_jumps   := TR7

    lda     #$00
    sta     name_length
    sta     name_jumps
    ldy     #CTX_NAME
    sta     (netdb_ctx),y

loop:
    jsr     name_check_end
    bcc     done

    ldy     #$00
    lda     (name_ptr),y
    beq     done        ; Root label : end of the name

    cmp     #$C0
    bcs     pointer     ; Compression pointer

    cmp     #$40
    bcs     done        ; Not used : malformed

    ; Label : length byte + chars
    sta     label_length

    ; '.' between labels
    lda     name_length
    beq     copy_char

    lda     #'.'
    jsr     add_char

copy_char:
    jsr     inc_name_ptr
    jsr     name_check_end
    bcc     done

    ldy     #$00
    lda     (name_ptr),y
    jsr     add_char

    dec     label_length
    bne     copy_char

    ; Next label
    jsr     inc_name_ptr
    jmp     loop

pointer:
    ; 6 high bits of the offset
    and     #$3F
    sta     offset_high

    ; Max DNS_MAX_JUMPS pointers (a pointer can point to itself)
    inc     name_jumps
    lda     name_jumps
    cmp     #DNS_MAX_JUMPS + 1
    bcs     done

    ; Low byte of the offset must be in the packet
    jsr     inc_name_ptr
    jsr     name_check_end
    bcc     done

    ; name_ptr = buffer + offset (14 bits), buffer = netdb_ctx + CTX_BUFFER
    ldy     #$00
    lda     (name_ptr),y
    clc
    adc     netdb_ctx
    sta     name_ptr
    lda     offset_high
    adc     netdb_ctx + 1
    sta     name_ptr + 1

    clc
    lda     name_ptr
    adc     #<CTX_BUFFER
    sta     name_ptr
    lda     name_ptr + 1
    adc     #>CTX_BUFFER
    sta     name_ptr + 1
    jmp     loop

done:
    rts

inc_name_ptr:
    inc     name_ptr
    bne     @out
    inc     name_ptr + 1

@out:
    rts

add_char:
    ; Add A to the name (if there is room) and keep it null terminated
    ldx     name_length
    cpx     #NETDB_H_NAME_SIZE - 1
    bcs     @full

    pha
    txa
    clc
    adc     #CTX_NAME
    tay
    pla
    sta     (netdb_ctx),y
    iny
    lda     #$00
    sta     (netdb_ctx),y
    inc     name_length

@full:
    rts

name_check_end:
    ; C = 1 if name_ptr < dns_end (one byte available), else C = 0
    lda     name_ptr
    cmp     dns_end
    lda     name_ptr + 1
    sbc     dns_end + 1
    bcs     @end

    sec
    rts

@end:
    clc
    rts
.endproc

.proc dns_check_avail
    ;;@brief Check that AX bytes are available from dns_ptr in the packet.
    ;;@inputA Low byte of the number of bytes
    ;;@inputX High byte of the number of bytes
    ;;@modifyMEM_TR4
    ;;@modifyMEM_TR5
    ;;@returnsC 1 if dns_ptr + AX <= dns_end, else 0

    check_avail_tmp := TR4

    clc
    adc     dns_ptr
    sta     check_avail_tmp
    txa
    adc     dns_ptr + 1
    sta     check_avail_tmp + 1
    bcs     not_available ; Overflow

    ; dns_end >= dns_ptr + AX ?
    lda     dns_end
    cmp     check_avail_tmp
    lda     dns_end + 1
    sbc     check_avail_tmp + 1
    rts

not_available:
    clc
    rts
.endproc

.proc dns_advance
    ;;@brief dns_ptr += AX
    ;;@inputA Low byte of the number of bytes
    ;;@inputX High byte of the number of bytes

    clc
    adc     dns_ptr
    sta     dns_ptr
    txa
    adc     dns_ptr + 1
    sta     dns_ptr + 1
    rts
.endproc

.proc dns_select_server
    ;;@brief Copy into the context (CTX_DNS) the DNS server to use : dns1 if it's not 0.0.0.0, else the DNS 1 (or DNS 2) of the kernel (DHCP), else dns_default (8.8.8.8).
    ;;@modifyMEM_RES Ptr to the IP to copy
    ;;@modifyMEM_TR2 Ptr to the buffer returned by the kernel (TR2 and TR3)
    ;;@modifyMEM_TR5
    ;;@modifyMEM_TR6 (XMALLOC in the kernel)
    ;;@modifyMEM_TR7 (XMALLOC in the kernel)

    network_info_ptr := TR2
    ip_or            := TR5

    ; dns1 set by the program ?
    lda     #<dns1
    sta     RES
    lda     #>dns1
    sta     RES + 1
    jsr     copy_ip
    bne     done

    ; Ask the kernel. X = $FF before the call : a kernel without KERNEL_GET_NETWORK_INFO
    ; returns from XBANK without setting X, so X is not KERNEL_NETWORK_INFO_OK
    ldx     #$FF
    lda     #KERNEL_GET_NETWORK_INFO
    BRK_TELEMON KERNEL_NETWORK_ROUTINES_NUMBER
    cpx     #KERNEL_NETWORK_INFO_OK
    bne     use_default        ; Network not started, no memory or old kernel : nothing to free

    ; A/Y = buffer, NULL is not expected with X = OK, but don't read it
    sta     network_info_ptr
    sty     network_info_ptr + 1
    ora     network_info_ptr + 1
    beq     use_default

    ; DNS 1
    clc
    lda     network_info_ptr
    adc     #NETWORK_INFO_DNS1
    sta     RES
    lda     network_info_ptr + 1
    adc     #$00
    sta     RES + 1
    jsr     copy_ip
    bne     free_network_info

    ; DNS 1 is 0.0.0.0 : try DNS 2
    clc
    lda     network_info_ptr
    adc     #NETWORK_INFO_DNS2
    sta     RES
    lda     network_info_ptr + 1
    adc     #$00
    sta     RES + 1
    jsr     copy_ip

free_network_info:
    ; Keep Z (Z = 1 : no DNS from the kernel) : mfree modifies the flags
    php
    mfree   (network_info_ptr)
    plp
    bne     done

use_default:
    lda     #<dns_default
    sta     RES
    lda     #>dns_default
    sta     RES + 1
    jsr     copy_ip

done:
    rts

copy_ip:
    ; Context (CTX_DNS) = 4 bytes at (RES). Returns Z = 1 if the IP is 0.0.0.0
    lda     #$00
    sta     ip_or
    ldx     #$00

@loop:
    txa
    tay
    lda     (RES),y
    pha
    ora     ip_or
    sta     ip_or
    txa
    clc
    adc     #CTX_DNS
    tay
    pla
    sta     (netdb_ctx),y
    inx
    cpx     #$04
    bne     @loop

    lda     ip_or
    rts
.endproc

; Read only data (can be in a ROM)

dns1:
    ; IP of the DNS server set by the program (exported : network order).
    ; 0.0.0.0 : use the DNS of the kernel (DHCP). Can't be changed from a ROM.
    .byte 0, 0, 0, 0

dns_default:
    ; DNS server used when dns1 is 0.0.0.0 and the kernel gives no DNS
    .byte 8, 8, 8, 8

dns_header:
    .byte $00,$00  ;- ID (set for each query with the VIA timers)
    .byte $01,$00  ;- Query parameters (recursion desired)
    .byte $00,$01  ;- Number of questions
    .byte $00,$00  ;- Number of answers
    .byte $00,$00  ;- Number of authority records
    .byte $00,$00  ;- Number of additional records

; Static result of gethostbyname (written only by gethostbyname, not by gethostbyname_r).
; Same layout as the result buffer of gethostbyname_r (netdb.inc) : don't change the order.

netdb_h_addr:
    ; IPv4 address found (network order)
    .res 4

netdb_dns_used:
    ; DNS server used by the last query (network order)
    .res 4

netdb_h_name:
    ; Name of the A record found (null terminated)
    .res NETDB_H_NAME_SIZE

.assert netdb_dns_used - netdb_h_addr = NETDB_RESULT_DNS, error, "netdb : netdb_dns_used must follow netdb_h_addr"
.assert netdb_h_name - netdb_h_addr = NETDB_RESULT_NAME, error, "netdb : netdb_h_name must follow netdb_dns_used"

; Answer with compression (dig www.yahoo.fr) : 3 answers, CNAME, CNAME, A
;         0x0000:  4500 00d9 31af 0000 4011 c41f c0a8 014d  E...1...@......M
;         0x0010:  c0a8 01a8 0035 00c8 00c5 8b22 0120 8180  .....5....."....
;         0x0020:  0001 0003 0004 0000 0377 7777 0579 6168  .........www.yah
;         0x0030:  6f6f 0266 7200 0001 0001 c00c 0005 0001  oo.fr...........
;         0x0040:  0000 00cf 000e 0272 6305 7961 686f 6f03  .......rc.yahoo.
;         0x0050:  636f 6d00 c02a 0005 0001 0000 00cf 0016  com..*..........
;         0x0060:  0373 7263 0367 3033 0879 6168 6f6f 646e  .src.g03.yahoodn
;         0x0070:  7303 6e65 7400 c044 0001 0001 0000 00d1  s.net..D........
;         0x0080:  0004 d452 6496 c048 0002 0001 0002 a2a4  ...Rd..H........
; DNS packet starts at 0x001c (ID 0120). "c0 0c" = www.yahoo.fr, "c0 2a" = rc.yahoo.com,
; "c0 44" = src.g03.yahoodns.net, A = 212.82.100.150
; The A record name is "c0 44" : the name of the result = "src.g03.yahoodns.net"
