#include "ByStoreM04Engine.h"
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#define TEXT UINT64_C(0x10000)
#define DATA UINT64_C(0x20000)
#define READ_ONLY UINT64_C(0x600000)
#define STACK UINT64_C(0x800000)
#define RETURN UINT32_C(0xd65f03c0)

static unsigned failures;
static unsigned total;

static void expect(const char *test, int passed) {
    ++total;
    failures += !passed;
    printf("%s %s\n", passed ? "PASS" : "FAIL", test);
}

struct fixture {
    bystore_m04_control control;
    bystore_m04_region regions[3];
    bystore_m04_request request;
    uint64_t state;
    uint64_t initial;
    uint64_t candidate;
    bystore_m04_result result;
};

static int prepare(struct fixture *f, const uint32_t *program, uint64_t program_length) {
    memset(f, 0, sizeof(*f));
    f->state = 40;
    f->initial = 73;
    f->candidate = 19;
    f->result.x0 = 23;
    f->regions[0] = (bystore_m04_region){TEXT, BYSTORE_M04_PAGE_BYTES,
        (const uint8_t *)program, program_length, BYSTORE_M04_RX, 0};
    f->regions[1] = (bystore_m04_region){DATA, BYSTORE_M04_PAGE_BYTES,
        (const uint8_t *)&f->state, sizeof(f->state), BYSTORE_M04_RW, 0};
    f->regions[2] = (bystore_m04_region){READ_ONLY, BYSTORE_M04_PAGE_BYTES,
        (const uint8_t *)&f->initial, sizeof(f->initial), BYSTORE_M04_R, 0};
    f->request = (bystore_m04_request){
        .abi = BYSTORE_M04_ENGINE_ABI,
        .region_count = 3,
        .regions = f->regions,
        .generation = 2,
        .entry_pc = TEXT,
        .stack_base = STACK,
        .stack_length = BYSTORE_M04_PAGE_BYTES,
        .initial_x = {DATA, 0, 0, 0, 0, 0, 0, 0},
        .output_address = DATA,
        .output_length = sizeof(f->candidate),
        .remaining_nanoseconds = BYSTORE_M04_MAX_NANOSECONDS,
        .instruction_limit = 128
    };
    return bystore_m04_control_init(&f->control, f->request.generation) == BYSTORE_M04_OK;
}

static int32_t run(struct fixture *f) {
    return bystore_m04_run(&f->control, &f->request, (uint8_t *)&f->candidate, &f->result);
}

static int untouched(const struct fixture *f) {
    return f->candidate == 19 && f->result.x0 == 23 && f->state == 40;
}

/* Original synthetic integer programs. No loader, external service or proprietary image. */
static const uint32_t arithmetic[] = {
    0xf9400001, /* ldr x1, [x0] */
    0x91000821, /* add x1, x1, #2 */
    0xf9000001, /* str x1, [x0] */
    0xaa0103e0, /* mov x0, x1 */
    RETURN
};
static const uint32_t write_word[] = {0xf9000001, RETURN};
static const uint32_t read_word[] = {0xf9400001, RETURN};
static const uint32_t branch[] = {0xd61f0000, RETURN};
static const uint32_t loop[] = {0x14000000};
static const uint32_t callback[] = {
    0xaa1e03f3, /* mov x19, x30 */
    0xd63f0200, /* blr x16 */
    0xaa1303fe, /* mov x30, x19 */
    RETURN
};

static void positive_and_memory(void) {
    struct fixture f;
    expect("integer, full-width buffer and independent input",
        prepare(&f, arithmetic, sizeof(arithmetic)) && run(&f) == BYSTORE_M04_OK &&
        f.result.x0 == 42 && f.candidate == 42 && f.state == 40);
    expect("completed attempt cannot run again", run(&f) == BYSTORE_M04_UNAVAILABLE && f.candidate == 42);
    const uint64_t rejected_stores[] = {TEXT, READ_ONLY, DATA + BYSTORE_M04_PAGE_BYTES - 4, UINT64_MAX - 3};
    for (unsigned i = 0; i < sizeof(rejected_stores) / sizeof(*rejected_stores); ++i) {
        prepare(&f, write_word, sizeof(write_word));
        f.request.initial_x[0] = rejected_stores[i];
        f.request.initial_x[1] = UINT64_C(0xffffffffffffffff);
        const char *names[] = {"RX write", "R write", "write crosses region end", "write wraps address"};
        expect(names[i], run(&f) == BYSTORE_M04_MEMORY_FAULT && untouched(&f));
    }
    prepare(&f, read_word, sizeof(read_word));
    f.request.initial_x[0] = DATA + BYSTORE_M04_PAGE_BYTES - 4;
    expect("read crosses region end", run(&f) == BYSTORE_M04_MEMORY_FAULT && untouched(&f));

    prepare(&f, branch, sizeof(branch));
    expect("fetch from RW", run(&f) == BYSTORE_M04_FORBIDDEN_EXIT && untouched(&f));
    prepare(&f, branch, sizeof(branch));
    f.request.initial_x[0] = BYSTORE_M04_RETURN_PC;
    expect("arbitrary jump cannot impersonate return", run(&f) == BYSTORE_M04_FORBIDDEN_EXIT && untouched(&f));

    static const uint32_t breakpoint[] = {0xd4200000, RETURN};
    prepare(&f, breakpoint, sizeof(breakpoint));
    expect("unapproved guest exception is terminal", run(&f) == BYSTORE_M04_FORBIDDEN_EXIT && untouched(&f));

    static const uint32_t prefix_then_fault[] = {0xf9000001, 0xf9000041, RETURN};
    prepare(&f, prefix_then_fault, sizeof(prefix_then_fault));
    f.request.initial_x[1] = 82;
    f.request.initial_x[2] = DATA + BYSTORE_M04_PAGE_BYTES - 4;
    expect("discard visible prefix after later guest fault", run(&f) == BYSTORE_M04_MEMORY_FAULT && untouched(&f));
    expect("fresh attempt after guest fault", prepare(&f, arithmetic, sizeof(arithmetic)) &&
        run(&f) == BYSTORE_M04_OK && f.candidate == 42);
}

static void compare_native_arithmetic(void) {
    struct fixture f;
    int equal = 1;
    for (uint64_t i = 0; i < 1024; ++i) {
        if (!prepare(&f, arithmetic, sizeof(arithmetic))) {
            equal = 0;
            break;
        }
        f.state = UINT64_MAX - i * UINT64_C(0x9e3779b1);
        const uint64_t expected = f.state + UINT64_C(2);
        equal &= run(&f) == BYSTORE_M04_OK && f.candidate == expected && f.result.x0 == expected;
    }
    expect("1024 differential native arithmetic comparisons", equal);
}

static void callback_bounds(void) {
    struct fixture f;
    prepare(&f, callback, sizeof(callback));
    f.request.callback_limit = 1;
    f.request.callback_call_site = TEXT + 4;
    f.request.initial_x[1] = READ_ONLY;
    f.request.initial_x[2] = sizeof(f.initial);
    expect("bound callback preserves return and copies full guest span",
        run(&f) == BYSTORE_M04_OK && f.candidate == 73 && f.result.callbacks == 1 && f.initial == 73);

    prepare(&f, callback, sizeof(callback));
    f.request.callback_limit = 1;
    f.request.callback_call_site = TEXT;
    f.request.initial_x[1] = READ_ONLY;
    f.request.initial_x[2] = sizeof(f.initial);
    expect("incorrect callback call site", run(&f) == BYSTORE_M04_CALLBACK_REJECTED && untouched(&f));

    prepare(&f, callback, sizeof(callback));
    f.request.callback_limit = 1;
    f.request.callback_call_site = TEXT + 4;
    f.request.initial_x[1] = READ_ONLY + BYSTORE_M04_PAGE_BYTES - 4;
    f.request.initial_x[2] = sizeof(f.initial);
    expect("callback rejects partial source span", run(&f) == BYSTORE_M04_CALLBACK_REJECTED && untouched(&f));

    prepare(&f, callback, sizeof(callback));
    f.request.callback_limit = 1;
    f.request.callback_call_site = TEXT + 4;
    f.request.initial_x[0] = READ_ONLY;
    f.request.initial_x[1] = DATA;
    f.request.initial_x[2] = sizeof(f.initial);
    expect("callback rejects write to immutable region", run(&f) == BYSTORE_M04_CALLBACK_REJECTED && untouched(&f));

    prepare(&f, callback, sizeof(callback));
    f.request.initial_x[1] = READ_ONLY;
    f.request.initial_x[2] = sizeof(f.initial);
    expect("disabled callback", run(&f) == BYSTORE_M04_CALLBACK_REJECTED && untouched(&f));
}

static void admission_and_budgets(void) {
    struct fixture f;
    prepare(&f, arithmetic, sizeof(arithmetic));
    f.regions[1].length = BYSTORE_M04_MAX_MEMORY - 3 * BYSTORE_M04_PAGE_BYTES;
    expect("aggregate memory exact limit", run(&f) == BYSTORE_M04_OK && f.candidate == 42);
    prepare(&f, arithmetic, sizeof(arithmetic));
    f.regions[1].length = BYSTORE_M04_MAX_MEMORY - 2 * BYSTORE_M04_PAGE_BYTES;
    expect("aggregate memory above limit", run(&f) == BYSTORE_M04_RESOURCE_LIMIT && untouched(&f));

    prepare(&f, arithmetic, sizeof(arithmetic));
    f.regions[1].base = STACK - BYSTORE_M04_PAGE_BYTES;
    expect("stack guard is unmapped", run(&f) == BYSTORE_M04_INVALID_INPUT && untouched(&f));
    prepare(&f, arithmetic, sizeof(arithmetic));
    f.regions[1].permissions = 7;
    expect("write plus execute rejected before allocation", run(&f) == BYSTORE_M04_INVALID_INPUT && untouched(&f));
    prepare(&f, arithmetic, sizeof(arithmetic));
    f.request.output_length = BYSTORE_M04_MAX_TRANSFER + 1;
    expect("output bound", run(&f) == BYSTORE_M04_INVALID_INPUT && untouched(&f));
    prepare(&f, arithmetic, sizeof(arithmetic));
    f.request.region_count = BYSTORE_M04_MAX_REGIONS + 1;
    expect("region count bound before reading region list", run(&f) == BYSTORE_M04_INVALID_INPUT && untouched(&f));

    prepare(&f, loop, sizeof(loop));
    f.request.instruction_limit = 37;
    expect("finite instruction budget", run(&f) == BYSTORE_M04_INSTRUCTION_LIMIT && untouched(&f));
    prepare(&f, loop, sizeof(loop));
    f.request.remaining_nanoseconds = 0;
    expect("expired deadline", run(&f) == BYSTORE_M04_DEADLINE && untouched(&f));
    prepare(&f, loop, sizeof(loop));
    f.request.instruction_limit = BYSTORE_M04_MAX_INSTRUCTIONS;
    f.request.remaining_nanoseconds = 2 * UINT64_C(1000000);
    expect("live deadline stops an endless guest", run(&f) == BYSTORE_M04_DEADLINE && untouched(&f));
    prepare(&f, loop, sizeof(loop));
    f.request.remaining_nanoseconds = BYSTORE_M04_MAX_NANOSECONDS + 1;
    expect("request cannot enlarge hard deadline", run(&f) == BYSTORE_M04_INVALID_INPUT && untouched(&f));

    prepare(&f, arithmetic, sizeof(arithmetic));
    const int32_t stopped = bystore_m04_control_signal(&f.control, f.request.generation, BYSTORE_M04_CANCEL);
    expect("cancelled before guest admission", stopped == BYSTORE_M04_OK && run(&f) == BYSTORE_M04_CANCELLED && untouched(&f));
    prepare(&f, arithmetic, sizeof(arithmetic));
    ++f.request.generation;
    expect("wrong generation", run(&f) == BYSTORE_M04_STALE && untouched(&f));
}

struct worker {
    struct fixture fixture;
    int32_t status;
};

static void *run_worker(void *arg) {
    struct worker *worker = arg;
    worker->status = run(&worker->fixture);
    return NULL;
}

static void lifetime(void) {
    struct worker workers[4];
    pthread_t threads[4];
    unsigned started = 0;
    for (unsigned i = 0; i < 4; ++i) {
        prepare(&workers[i].fixture, arithmetic, sizeof(arithmetic));
        workers[i].fixture.state += i;
        if (pthread_create(&threads[i], NULL, run_worker, &workers[i]) != 0) break;
        ++started;
    }
    int isolated = started == 4;
    for (unsigned i = 0; i < started; ++i) {
        isolated &= pthread_join(threads[i], NULL) == 0;
        isolated &= workers[i].status == BYSTORE_M04_OK && workers[i].fixture.candidate == 42 + i;
    }
    expect("independent concurrent contexts", isolated);

    struct worker worker;
    prepare(&worker.fixture, loop, sizeof(loop));
    worker.fixture.request.instruction_limit = BYSTORE_M04_MAX_INSTRUCTIONS;
    // A real worker owns this context. Only the exact generation can close it.
    pthread_t thread;
    if (pthread_create(&thread, NULL, run_worker, &worker) != 0) {
        expect("revocation and drain", 0);
        return;
    }
    struct timespec delay = {0, 50 * 1000};
    unsigned attempts = 0;
    while (attempts < 500 && !bystore_m04_control_is_running(&worker.fixture.control, 2)) {
        nanosleep(&delay, NULL);
        ++attempts;
    }
    const int32_t wrong = bystore_m04_control_signal(&worker.fixture.control, 3, BYSTORE_M04_REVOKE);
    const int32_t stopped = bystore_m04_control_signal(&worker.fixture.control, 2, BYSTORE_M04_REVOKE);
    const int drained = pthread_join(thread, NULL) == 0;
    expect("revocation and drain",
        attempts < 500 && wrong == BYSTORE_M04_STALE && stopped == BYSTORE_M04_OK &&
        drained && worker.status == BYSTORE_M04_STALE && untouched(&worker.fixture));
}

int main(void) {
    _Static_assert(sizeof(bystore_m04_control) == 16, "control ABI");
    positive_and_memory();
    compare_native_arithmetic();
    callback_bounds();
    admission_and_budgets();
    lifetime();
    printf("ABI v%u total=%u failed=%u\n", BYSTORE_M04_ENGINE_ABI, total, failures);
    return failures != 0;
}
