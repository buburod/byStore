#ifndef BYSTORE_M04_ENGINE_H
#define BYSTORE_M04_ENGINE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BYSTORE_M04_ENGINE_ABI 1u
#define BYSTORE_M04_PAGE_BYTES 4096u
#define BYSTORE_M04_MAX_REGIONS 8u
#define BYSTORE_M04_MAX_MEMORY (4u * 1024u * 1024u)
#define BYSTORE_M04_MAX_TRANSFER 65536u
#define BYSTORE_M04_MAX_INSTRUCTIONS 1000000u
#define BYSTORE_M04_MAX_CALLBACKS 16u
#define BYSTORE_M04_MAX_NANOSECONDS 250000000u
#define BYSTORE_M04_CALLBACK_PC UINT64_C(0x0000fffffffef000)
#define BYSTORE_M04_RETURN_PC UINT64_C(0x0000fffffffef004)

enum {
    BYSTORE_M04_OK = 0,
    BYSTORE_M04_INVALID_INPUT = 1,
    BYSTORE_M04_UNAVAILABLE = 2,
    BYSTORE_M04_DEADLINE = 3,
    BYSTORE_M04_CANCELLED = 4,
    BYSTORE_M04_STALE = 5,
    BYSTORE_M04_INSTRUCTION_LIMIT = 6,
    BYSTORE_M04_MEMORY_FAULT = 7,
    BYSTORE_M04_FORBIDDEN_EXIT = 8,
    BYSTORE_M04_CALLBACK_REJECTED = 9,
    BYSTORE_M04_RESOURCE_LIMIT = 10
};

enum {
    BYSTORE_M04_R = 1,
    BYSTORE_M04_RW = 3,
    BYSTORE_M04_RX = 5
};

enum {
    BYSTORE_M04_CANCEL = 1,
    BYSTORE_M04_REVOKE = 2
};

/* Caller-owned aligned storage. Initialize once per attempt; only these functions read
   or write the words. Keep the storage alive until the synchronous run and all
   signaling calls return. Neither reinitialization nor release may race a call. */
typedef struct {
    uint64_t private_words[2];
} bystore_m04_control;

typedef struct {
    uint64_t base;
    uint64_t length;
    const uint8_t *initial;
    uint64_t initial_length;
    uint32_t permissions;
    uint32_t reserved;
} bystore_m04_region;

typedef struct {
    uint32_t abi;
    uint32_t region_count;
    const bystore_m04_region *regions;
    uint64_t generation;
    uint64_t entry_pc;
    uint64_t stack_base;
    uint64_t stack_length;
    uint64_t initial_x[8];
    uint64_t output_address;
    uint64_t output_length;
    uint64_t remaining_nanoseconds;
    uint32_t instruction_limit;
    uint32_t callback_limit;
    uint64_t callback_call_site;
} bystore_m04_request;

typedef struct {
    uint64_t x0;
    uint32_t instructions;
    uint32_t callbacks;
} bystore_m04_result;

/* The native caller supplies valid, correctly aligned and live buffers, admitted
   synthetic code, and the exact current M04 generation. Inputs remain read-only,
   and result/output buffers must be distinct from inputs, control and each other.
   The engine maps private copies, performs no host I/O, and consumes each control
   at most once. The builtin callback is an explicitly bound guest-to-guest copy:
   X0 is destination, X1 source, X2 length; X16 identifies the gate.
   Only successful, fully retired attempts write result or output. */
int32_t bystore_m04_control_init(bystore_m04_control *control, uint64_t generation);
int32_t bystore_m04_control_signal(bystore_m04_control *control, uint64_t generation, uint32_t reason);
/* Observation only. A stopped control can still be draining; wait for run to return. */
uint32_t bystore_m04_control_is_running(const bystore_m04_control *control, uint64_t generation);
int32_t bystore_m04_run(bystore_m04_control *control, const bystore_m04_request *request,
                       uint8_t *output, bystore_m04_result *result);

#ifdef __cplusplus
}
#endif
#endif
