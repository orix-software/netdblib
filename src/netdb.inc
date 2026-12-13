.macro  BRK_KERNEL   value
        .byte $00,value
.endmacro

; Error codes returned in X by gethostbyname when A = 0
; (values follow h_errno, they do not overlap socket errno values)
NETDB_HOST_NOT_FOUND = 1 ; NXDOMAIN : the name does not exist
NETDB_TRY_AGAIN      = 2 ; SERVFAIL : temporary failure on the dns server
NETDB_NO_RECOVERY    = 3 ; Bad name, malformed answer, refused query...
NETDB_NO_DATA        = 4 ; The name exists but has no IPv4 (A) record
NETDB_NO_MEMORY      = 5 ; malloc failed



; Result buffer of gethostbyname_r (ptr in RESB before the call). gethostbyname uses the same
; layout for its static result : netdb_h_addr, netdb_dns_used, netdb_h_name
NETDB_H_NAME_SIZE    = 64 ; 63 chars + 0
NETDB_RESULT_ADDR    = 0  ; 4 bytes : IPv4 address found (network order)
NETDB_RESULT_DNS     = 4  ; 4 bytes : DNS server used (network order)
NETDB_RESULT_NAME    = 8  ; NETDB_H_NAME_SIZE bytes : name of the A record (null terminated)
NETDB_RESULT_SIZE    = NETDB_RESULT_NAME + NETDB_H_NAME_SIZE ; 72 bytes
