from app.system import CpuSampler


class FakeClock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


class FakeCpu:
    """Records calls and returns a different value each time."""

    def __init__(self) -> None:
        self.calls: list[float | None] = []

    def __call__(self, interval=None) -> float:
        self.calls.append(interval)
        return float(len(self.calls) * 10)


def make_sampler():
    clock, cpu = FakeClock(), FakeCpu()
    return CpuSampler(cpu_percent=cpu, clock=clock, min_interval=0.5), clock, cpu


def test_prime_takes_one_short_blocking_sample():
    sampler, _, cpu = make_sampler()
    sampler.prime()
    assert cpu.calls == [0.1]


def test_read_after_interval_is_non_blocking():
    sampler, clock, cpu = make_sampler()
    sampler.prime()
    clock.now += 1.0
    assert sampler.read() == 20.0
    assert cpu.calls == [0.1, None]  # None = psutil's non-blocking mode


def test_reads_within_min_interval_reuse_cached_value():
    sampler, clock, cpu = make_sampler()
    sampler.prime()
    clock.now += 0.1
    first = sampler.read()
    second = sampler.read()
    assert first == second == 10.0
    assert cpu.calls == [0.1]  # no extra psutil calls


def test_unprimed_read_establishes_baseline_once():
    sampler, clock, cpu = make_sampler()
    assert sampler.read() == 10.0
    clock.now += 1.0
    assert sampler.read() == 20.0
    assert cpu.calls == [0.1, None]
