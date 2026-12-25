use rsemu_core::exec::{ExitMask, ExitReason, ExitingCore};
use rsemu_core::space::{AddressSpace, MemAttrs, Perms, RamStore, Region, UnassignedPolicy};
use rsemu_cpu_arm::a64::{Config, Cpu, sysreg::El};
use std::mem::{align_of, size_of};
use std::ops::Range;
use std::ptr;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

const ABI: u32 = 1;
const PAGE: u64 = 4096;
const MAX_REGIONS: usize = 8;
const MAX_MEMORY: u64 = 4 * 1024 * 1024;
const MAX_STACK: u64 = 256 * 1024;
const MAX_TRANSFER: u64 = 65_536;
const MAX_STEPS: u32 = 1_000_000;
const MAX_CALLBACKS: u32 = 16;
const MAX_TIME: u64 = 250_000_000;
const MAX_ACTIVE: usize = 4;
const CALLBACK_PC: u64 = 0x0000_ffff_fffe_f000;
const RETURN_PC: u64 = CALLBACK_PC + 4;
const RET_X30: u32 = 0xd65f_03c0;
const BLR_X16: u32 = 0xd63f_0200;

const NEW: u64 = 0;
const ACTIVE: u64 = 1;
const CANCELLED: u64 = 2;
const REVOKED: u64 = 3;
const FINISHED: u64 = 4;
static RUNNING: AtomicUsize = AtomicUsize::new(0);

#[repr(i32)]
#[derive(Clone, Copy)]
enum Status {
    Invalid = 1,
    Unavailable = 2,
    Deadline = 3,
    Cancelled = 4,
    Stale = 5,
    Instructions = 6,
    Memory = 7,
    Exit = 8,
    Callback = 9,
    Resource = 10,
}

#[repr(C)]
struct Control {
    state: AtomicU64,
    generation: u64,
}

const _: () = assert!(size_of::<Control>() == 16 && align_of::<Control>() == 8);

#[repr(C)]
#[derive(Clone, Copy)]
struct Segment {
    base: u64,
    length: u64,
    initial: *const u8,
    initial_length: u64,
    permissions: u32,
    reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Request {
    abi: u32,
    region_count: u32,
    regions: *const Segment,
    generation: u64,
    entry_pc: u64,
    stack_base: u64,
    stack_length: u64,
    initial_x: [u64; 8],
    output_address: u64,
    output_length: u64,
    remaining_nanoseconds: u64,
    instruction_limit: u32,
    callback_limit: u32,
    callback_call_site: u64,
}

#[repr(C)]
struct Candidate {
    x0: u64,
    instructions: u32,
    callbacks: u32,
}

fn valid_ptr<T>(address: *const T, count: usize) -> bool {
    if count == 0 {
        return true;
    }
    let from = address as usize;
    from != 0 && from.is_multiple_of(align_of::<T>())
        && count.checked_mul(size_of::<T>()).is_some_and(|bytes| from.checked_add(bytes).is_some())
}

fn state_error(state: u64) -> Status {
    match state {
        CANCELLED => Status::Cancelled,
        REVOKED => Status::Stale,
        _ => Status::Unavailable,
    }
}

struct Admission<'a>(&'a Control);

impl Drop for Admission<'_> {
    fn drop(&mut self) {
        self.0.state.store(FINISHED, Ordering::Release);
    }
}

struct ExecutionSlot;

impl ExecutionSlot {
    fn enter() -> Result<Self, Status> {
        RUNNING
            .try_update(Ordering::AcqRel, Ordering::Acquire, |count| {
                (count < MAX_ACTIVE).then_some(count + 1)
            })
            .map(|_| Self)
            .map_err(|_| Status::Resource)
    }
}

impl Drop for ExecutionSlot {
    fn drop(&mut self) {
        RUNNING.fetch_sub(1, Ordering::Release);
    }
}

fn check(control: &Control, deadline: Instant) -> Result<(), Status> {
    let state = control.state.load(Ordering::Acquire);
    if state != ACTIVE {
        return Err(state_error(state));
    }
    if Instant::now() >= deadline {
        return Err(Status::Deadline);
    }
    Ok(())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn bystore_m04_control_init(control: *mut Control, generation: u64) -> i32 {
    if generation == 0 || !valid_ptr(control, 1) {
        return Status::Invalid as i32;
    }
    // The host owns the storage and initializes before publishing it to any worker.
    unsafe { ptr::write(control, Control { state: AtomicU64::new(NEW), generation }) };
    0
}

#[unsafe(no_mangle)]
unsafe extern "C" fn bystore_m04_control_signal(control: *const Control, generation: u64, reason: u32) -> i32 {
    if !valid_ptr(control, 1) {
        return Status::Invalid as i32;
    }
    let control = unsafe { &*control };
    if generation != control.generation {
        return Status::Stale as i32;
    }
    let requested = match reason {
        1 => CANCELLED,
        2 => REVOKED,
        _ => return Status::Invalid as i32,
    };
    match control.state.try_update(Ordering::AcqRel, Ordering::Acquire, |state| {
        (state == NEW || state == ACTIVE).then_some(requested)
    }) {
        Ok(_) => 0,
        Err(already) if already == requested => 0,
        Err(already) => state_error(already) as i32,
    }
}

struct MappedRegion {
    range: Range<u64>,
    permissions: u32,
    memory: Arc<RamStore>,
}

impl Drop for MappedRegion {
    fn drop(&mut self) {
        // This is the original, exact length of this attempt's owned RamStore.
        let _ = self.memory.fill(0, self.range.end - self.range.start, 0);
    }
}

struct Machine {
    cpu: Cpu,
    regions: Vec<MappedRegion>,
}

impl Drop for Machine {
    fn drop(&mut self) {
        for register in 0..31 {
            self.cpu.set_x(register, 0);
        }
        for register in 0..32 {
            self.cpu.set_v(register, 0);
        }
        self.cpu.set_sp(0);
        self.cpu.set_pc(0);
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn bystore_m04_control_is_running(control: *const Control, generation: u64) -> u32 {
    if !valid_ptr(control, 1) {
        return 0;
    }
    let control = unsafe { &*control };
    u32::from(control.generation == generation && control.state.load(Ordering::Acquire) == ACTIVE)
}

fn address_range(base: u64, len: u64) -> Result<Range<u64>, Status> {
    let end = base.checked_add(len).ok_or(Status::Invalid)?;
    if base < PAGE || base % PAGE != 0 || len == 0 || len % PAGE != 0 || end > CALLBACK_PC {
        return Err(Status::Invalid);
    }
    Ok(base..end)
}

fn overlaps(a: &Range<u64>, b: &Range<u64>) -> bool {
    a.start < b.end && b.start < a.end
}

fn span_in(range: &Range<u64>, address: u64, len: u64) -> bool {
    len > 0 && address >= range.start && address.checked_add(len).is_some_and(|end| end <= range.end)
}

impl Machine {
    fn create(request: &Request, control: &Control, deadline: Instant) -> Result<Self, Status> {
        let stack = address_range(request.stack_base, request.stack_length)?;
        if request.stack_length > MAX_STACK {
            return Err(Status::Invalid);
        }
        let guard_start = stack.start.checked_sub(PAGE).ok_or(Status::Invalid)?;
        let guard_end = stack.end.checked_add(PAGE).filter(|end| *end <= CALLBACK_PC).ok_or(Status::Invalid)?;
        let stack_guards = guard_start..guard_end;
        let supplied = unsafe { std::slice::from_raw_parts(request.regions, request.region_count as usize) };
        let mut spans = Vec::new();
        spans.try_reserve_exact(supplied.len()).map_err(|_| Status::Resource)?;
        let mut allocated = request.stack_length;
        for segment in supplied {
            let range = address_range(segment.base, segment.length)?;
            if segment.reserved != 0 || !matches!(segment.permissions, 1 | 3 | 5)
                || segment.initial_length > segment.length || !valid_ptr(segment.initial, segment.initial_length as usize)
                || overlaps(&range, &stack_guards) || spans.iter().any(|prior| overlaps(prior, &range)) {
                return Err(Status::Invalid);
            }
            allocated = allocated.checked_add(segment.length).filter(|bytes| *bytes <= MAX_MEMORY).ok_or(Status::Resource)?;
            spans.push(range);
        }
        if request.output_length != 0 && !supplied.iter().zip(&spans).any(|(segment, span)| {
            segment.permissions == 3 && span_in(span, request.output_address, request.output_length)
        }) {
            return Err(Status::Invalid);
        }
        let space = AddressSpace::new("M04", 48).with_unassigned(UnassignedPolicy::FAULT);
        let mut regions = Vec::new();
        regions.try_reserve_exact(supplied.len() + 1).map_err(|_| Status::Resource)?;
        for (segment, range) in supplied.iter().zip(spans) {
            check(control, deadline)?;
            let memory = Arc::new(RamStore::try_new(segment.length).map_err(|_| Status::Resource)?);
            let region = MappedRegion { range, permissions: segment.permissions, memory };
            if segment.initial_length > 0 {
                let initial = unsafe { std::slice::from_raw_parts(segment.initial, segment.initial_length as usize) };
                copy_into(&region.memory, initial, control, deadline)?;
            }
            let permissions = match segment.permissions {
                1 => Perms::READ,
                3 => Perms::RW,
                5 => Perms::RX,
                _ => return Err(Status::Invalid),
            };
            space.topology().map_with_perms(Region::ram("image", region.memory.clone()), region.range.start, permissions)
                .map_err(|_| Status::Memory)?;
            regions.push(region);
        }
        check(control, deadline)?;
        let stack_memory = Arc::new(RamStore::try_new(request.stack_length).map_err(|_| Status::Resource)?);
        space.topology().map_with_perms(Region::ram("stack", stack_memory.clone()), stack.start, Perms::RW)
            .map_err(|_| Status::Memory)?;
        let stack_end = stack.end;
        regions.push(MappedRegion { range: stack, permissions: 3, memory: stack_memory });
        let cpu = Cpu::new(Config::neoverse_n1().with_reset_vector(request.entry_pc));
        cpu.attach_space(Arc::new(space));
        cpu.set_exit_mask(ExitMask::USER.with(ExitReason::BREAKPOINT));
        let mut registers = cpu.sysregs();
        registers.el = El::El0;
        registers.spsel = false;
        registers.cpacr = 3 << 20;
        cpu.set_sysregs(registers);
        cpu.set_sp(stack_end);
        cpu.set_x(16, CALLBACK_PC);
        cpu.set_x(30, RETURN_PC);
        for (register, value) in (0_u32..).zip(&request.initial_x) {
            cpu.set_x(register, *value);
        }
        Ok(Self { cpu, regions })
    }

    fn accepts(&self, address: u64, length: u64, permission: u32) -> bool {
        self.regions.iter().any(|region| {
            region.permissions & permission == permission && span_in(&region.range, address, length)
        })
    }

    fn read_word(&self, address: u64) -> Result<u32, Status> {
        if address % 4 != 0 || !self.accepts(address, 4, 5) {
            return Err(Status::Exit);
        }
        let mut word = [0; 4];
        self.cpu.space().ok_or(Status::Memory)?.read_bytes(address, &mut word, MemAttrs::DEFAULT)
            .map_err(|_| Status::Memory)?;
        Ok(u32::from_le_bytes(word))
    }

    fn execute(&self, request: &Request, control: &Control, deadline: Instant) -> Result<Candidate, Status> {
        let mut steps = 0;
        let mut callbacks = 0;
        let mut copied = 0;
        let mut last = None;
        loop {
            check(control, deadline)?;
            let pc = self.cpu.pc();
            if self.cpu.el() != El::El0 {
                return Err(Status::Exit);
            }
            match pc {
                RETURN_PC if last.is_some_and(|(_, word)| word == RET_X30) => {
                    return Ok(Candidate { x0: self.cpu.x(0), instructions: steps, callbacks });
                }
                CALLBACK_PC => {
                    let site = request.callback_call_site;
                    let continuation = site.checked_add(4).ok_or(Status::Callback)?;
                    if callbacks == request.callback_limit || last != Some((site, BLR_X16))
                        || self.cpu.x(30) != continuation || !self.accepts(continuation, 4, 5) {
                        return Err(Status::Callback);
                    }
                    copied = self.copy_callback(copied, control, deadline)?;
                    callbacks += 1;
                    self.cpu.set_pc(continuation);
                    last = None;
                }
                _ => {
                    if steps == request.instruction_limit {
                        return Err(Status::Instructions);
                    }
                    let word = self.read_word(pc)?;
                    let (charge, exit) = self.cpu.step_to_exit();
                    steps += 1;
                    if let Some(exit) = exit {
                        return Err(if exit.reason == ExitReason::FAULT { Status::Memory } else { Status::Exit });
                    }
                    if charge == 0 || self.cpu.bus_faults() != 0 {
                        return Err(Status::Memory);
                    }
                    last = Some((pc, word));
                }
            }
        }
    }

    fn copy_callback(&self, copied: u64, control: &Control, deadline: Instant) -> Result<u64, Status> {
        let destination = self.cpu.x(0);
        let source = self.cpu.x(1);
        let length = self.cpu.x(2);
        let next = copied.checked_add(length).filter(|total| *total <= MAX_TRANSFER).ok_or(Status::Callback)?;
        if !self.accepts(source, length, 1) || !self.accepts(destination, length, 2) {
            return Err(Status::Callback);
        }
        let space = self.cpu.space().ok_or(Status::Memory)?;
        let mut bytes = Scratch::new(length)?;
        for offset in (0..length as usize).step_by(PAGE as usize) {
            check(control, deadline)?;
            let end = (offset + PAGE as usize).min(bytes.0.len());
            space.read_bytes(source + offset as u64, &mut bytes.0[offset..end], MemAttrs::DEFAULT)
                .map_err(|_| Status::Memory)?;
        }
        for offset in (0..length as usize).step_by(PAGE as usize) {
            check(control, deadline)?;
            let end = (offset + PAGE as usize).min(bytes.0.len());
            space.write_bytes(destination + offset as u64, &bytes.0[offset..end], MemAttrs::DEFAULT)
                .map_err(|_| Status::Memory)?;
        }
        check(control, deadline)?;
        self.cpu.set_x(0, length);
        Ok(next)
    }
}

struct Scratch(Vec<u8>);

impl Scratch {
    fn new(length: u64) -> Result<Self, Status> {
        let mut bytes = Vec::new();
        bytes.try_reserve_exact(length as usize).map_err(|_| Status::Resource)?;
        bytes.resize(length as usize, 0);
        Ok(Self(bytes))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        for byte in &mut self.0 {
            // The cleared scratch must not disappear as an unused ordinary write.
            unsafe { ptr::write_volatile(byte, 0) };
        }
    }
}

fn copy_into(memory: &RamStore, initial: &[u8], control: &Control, deadline: Instant) -> Result<(), Status> {
    for (page, bytes) in initial.chunks(PAGE as usize).enumerate() {
        check(control, deadline)?;
        for (offset, value) in bytes.iter().enumerate() {
            memory.write_u8(PAGE * page as u64 + offset as u64, *value).map_err(|_| Status::Memory)?;
        }
    }
    Ok(())
}

fn execute(
    control: &Control, request: &Request, output: *mut u8, result: *mut Candidate,
) -> Result<(), Status> {
    if request.generation == 0 || request.generation != control.generation {
        return Err(Status::Stale);
    }
    if request.abi != ABI || !(1..=MAX_REGIONS).contains(&(request.region_count as usize))
        || !valid_ptr(request.regions, request.region_count as usize) || !valid_ptr(result, 1)
        || request.output_length > MAX_TRANSFER || !valid_ptr(output, request.output_length as usize)
        || request.instruction_limit == 0 || request.instruction_limit > MAX_STEPS
        || request.callback_limit > MAX_CALLBACKS || request.remaining_nanoseconds > MAX_TIME {
        return Err(Status::Invalid);
    }
    let deadline = Instant::now().checked_add(Duration::from_nanos(request.remaining_nanoseconds)).ok_or(Status::Invalid)?;
    let _slot = ExecutionSlot::enter()?;
    control.state.compare_exchange(NEW, ACTIVE, Ordering::AcqRel, Ordering::Acquire).map_err(state_error)?;
    let _admission = Admission(control);
    check(control, deadline)?;
    let machine = Machine::create(request, control, deadline)?;
    let candidate = machine.execute(request, control, deadline)?;
    let mut buffer = Scratch::new(request.output_length)?;
    if !buffer.0.is_empty() {
        machine.cpu.space().ok_or(Status::Memory)?.read_bytes(request.output_address, &mut buffer.0, MemAttrs::DEFAULT)
            .map_err(|_| Status::Memory)?;
    }
    drop(machine);
    check(control, deadline)?;
    control.state.compare_exchange(ACTIVE, FINISHED, Ordering::AcqRel, Ordering::Acquire).map_err(state_error)?;
    // Only the terminal winner can publish. These buffers are owned by the native
    // caller and do not alias any guest mapping or attempt scratch.
    unsafe {
        if !buffer.0.is_empty() {
            ptr::copy_nonoverlapping(buffer.0.as_ptr(), output, buffer.0.len());
        }
        ptr::write(result, candidate);
    }
    Ok(())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn bystore_m04_run(
    control: *const Control, request: *const Request, output: *mut u8, result: *mut Candidate,
) -> i32 {
    if !valid_ptr(control, 1) || !valid_ptr(request, 1) {
        return Status::Invalid as i32;
    }
    let frozen = unsafe { ptr::read(request) };
    execute(unsafe { &*control }, &frozen, output, result).map_or_else(|status| status as i32, |()| 0)
}
