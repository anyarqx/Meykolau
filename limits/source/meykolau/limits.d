/// Exact rate limiting. No allocation, lock or clock of its own, and no dependency on
/// Luau or on native code.
module meykolau.limits;

import core.checkedint : mulu;
import core.time : convClockFreq, Duration, hnsecs, MonoTime;

/// A policy that many meters share: a sustained rate and the burst above it.
///
/// `Rate.init` admits nothing.
struct Rate
{
    private ulong gain, cost = 1, capacity;

    /// Admit `count` units in each `per` over time, and at most `burst` units at once.
    ///
    /// Everything is counted in integers, so the rate has no rounding error. A zero count makes
    /// the burst a single allowance that never comes back, and a zero burst admits nothing.
    ///
    /// Throws: `Exception` if `per` is not positive, or if the balance of
    /// a full burst does not fit in 63 bits. That takes ten million units on a daily rate.
    this(ulong count, Duration per, ulong burst) @safe pure
    {
        import std.exception : enforce;
        import std.numeric : gcd;

        enforce(per > Duration.zero, "The period of a rate must be positive");
        immutable ulong period = per.total!"hnsecs";
        immutable divisor = gcd(count, period);
        // Each 100 ns pays back `gain` and each unit costs `cost`.
        gain = count / divisor;
        cost = period / divisor;
        enforce(burst <= long.max / cost, "The burst of a rate is too large for its period");
        capacity = burst * cost;
    }

    /// The most units that a request can ever take.
    @property ulong burst() const @safe pure nothrow @nogc
    {
        return capacity / cost;
    }
}

/// The answer to a request. It converts to `bool`.
struct Admission
{
    /// The units were charged.
    bool granted;

    /// The time after which the same request succeeds if nothing else is charged.
    /// Zero for a granted request and `Duration.max` for one that can never succeed.
    Duration retryAfter;

    alias granted this;
}

/// One limited subject in 16 bytes. A new meter has its whole burst available.
///
/// A meter counts in the units of the rate that it is used with, so always pass the same
/// one, and call `change` when the policy of the subject changes. The caller synchronizes access
/// from several threads.
struct Meter
{
    private ulong debt;
    private long updated;

    /// Charge `units` or, when they do not fit, leave the balance unchanged.
    Admission take(in Rate rate, MonoTime now, ulong units = 1) @safe nothrow @nogc
    {
        bool overflow;
        immutable price = mulu(units, rate.cost, overflow);
        if (overflow || price > rate.capacity)
            return Admission(false, Duration.max);
        settle(rate, now);
        // Both terms fit in 63 bits.
        immutable total = debt + price;
        if (total <= rate.capacity)
        {
            debt = total;
            return Admission(true);
        }
        if (!rate.gain)
            return Admission(false, Duration.max);
        immutable missing = total - rate.capacity;
        return Admission(false, hnsecs(missing / rate.gain + (missing % rate.gain != 0)));
    }

    /// Continue under another policy. Units that were spent under `from` and have not come
    /// back stay spent under `to`, so a change of policy gives no capacity away.
    void change(in Rate from, in Rate to, MonoTime now) @safe nothrow @nogc
    {
        import core.int128 : Cent, mul, udivmod;

        settle(from, now);
        Cent rest;
        immutable units = udivmod(mul(Cent(lo: debt), Cent(lo: to.cost)), Cent(lo: from.cost), rest);
        debt = units.hi || units.lo >= long.max ? long.max : units.lo + (rest != Cent.init);
    }

    /// The whole burst is available again. Dropping an idle meter changes no later answer.
    bool idle(in Rate rate, MonoTime now) const @safe nothrow @nogc
    {
        immutable time = instant(now);
        return (time > updated ? remaining(rate, time) : debt) == 0;
    }

    private void settle(in Rate rate, MonoTime now) @safe nothrow @nogc
    {
        immutable time = instant(now);
        if (time > updated)
        {
            debt = remaining(rate, time);
            updated = time;
        }
    }

    /// The debt at a `time` after the last update.
    private ulong remaining(in Rate rate, long time) const @safe pure nothrow @nogc
    {
        bool overflow;
        immutable paid = mulu(cast(ulong)(time - updated), rate.gain, overflow);
        return overflow || paid >= debt ? 0 : debt - paid;
    }

    /// Absolute, so the fraction below 100 ns is never lost between two requests.
    private static long instant(MonoTime time) @safe nothrow @nogc
    {
        return convClockFreq(time.ticks, MonoTime.ticksPerSecond, 10_000_000);
    }
}

/// One limit of a request that must pass several.
struct Charge
{
    Meter* meter;
    Rate rate;
    ulong units = 1;
}

/// Charge every limit of a request or none of them.
///
/// A refusal tells the time after which the whole request fits. Name each meter once. A request
/// that repeats one is refused with `Duration.max` and charges nothing.
Admission takeAll(scope Charge[] charges, MonoTime now) @safe nothrow @nogc
{
    auto answer = Admission(true);

    foreach (i, ref Charge charge; charges)
    {
        // Each trial sees one charge alone, so a repeated meter could pass both and pay for one.
        foreach (ref Charge earlier; charges[0 .. i])
            if (earlier.meter is charge.meter)
                return Admission(false, Duration.max);
        Meter trial = *charge.meter;
        immutable part = trial.take(charge.rate, now, charge.units);
        answer.granted &= part.granted;
        if (part.retryAfter > answer.retryAfter)
            answer.retryAfter = part.retryAfter;
    }

    if (answer)
        foreach (ref Charge charge; charges)
            charge.meter.take(charge.rate, now, charge.units);
    return answer;
}

version (MeykolauTests)  : import std.exception : assertThrown, enforce;

unittest
{
    import core.time : msecs, seconds;

    immutable rate = Rate(2, 1.seconds, 2);
    auto now = MonoTime.zero + 1.seconds;
    Meter meter;
    enforce(meter.idle(rate, now) && meter.take(rate, now, 2) && !meter.idle(rate, now));
    immutable refused = meter.take(rate, now);
    enforce(!refused && refused.retryAfter == 500.msecs);
    enforce(!meter.take(rate, now + 499.msecs) && meter.take(rate, now + 500.msecs));
    enforce(meter.idle(rate, now + 1500.msecs));
    // A clock that seems to step back never pays a debt twice.
    enforce(meter.take(rate, now + 1500.msecs, 2) && !meter.take(rate, now));
    enforce(!meter.take(rate, now + 1999.msecs) && meter.take(rate, now + 2000.msecs));
}

unittest
{
    import core.time : days, seconds;

    immutable now = MonoTime.zero + 3.seconds;
    // Nothing is admitted without a burst, and no request can wait for one above it.
    foreach (closed; [Rate.init, Rate(5, 1.seconds, 0)])
    {
        Meter meter;
        enforce(!meter.take(closed, now) && meter.take(closed, now).retryAfter == Duration.max);
        enforce(meter.take(closed, now, 0) && meter.idle(closed, now));
    }

    // A burst that refills more slowly than the machine has been running starts full.
    immutable daily = Rate(100_000, 1.days, 100_000);
    Meter fresh;
    enforce(fresh.take(daily, now, 100_000) && !fresh.take(daily, now));
    enforce(fresh.take(daily, now, 1).retryAfter == 8640.hnsecs * 1000);

    // Extreme policies stay exact or are refused. None of them wraps around.
    immutable vast = Rate(ulong.max, 1.hnsecs, long.max);
    enforce(vast.burst == long.max);
    Meter spent;
    enforce(spent.take(vast, now, long.max) && !spent.take(vast, now));
    enforce(spent.take(vast, now + 1.hnsecs, long.max));

    // Here the repayment is a multiple of 2 ^^ 64.
    immutable fast = Rate(1UL << 40, 1.hnsecs, 1UL << 41);
    Meter wrapped;
    enforce(wrapped.take(fast, now, fast.burst) && wrapped.idle(fast, now + hnsecs(1 << 24)));
    immutable slow = Rate(1, Duration.max, 1);
    enforce(slow.burst == 1 && Rate(99_991, 1.days, 10_000_000).burst == 10_000_000);
    assertThrown(Rate(1, Duration.max, 2));
    assertThrown(Rate(99_991, 1.days, ulong.max));
    Meter patient;
    enforce(patient.take(slow, now) && patient.take(slow, now).retryAfter == Duration.max);

    // A single allowance.
    immutable once = Rate(0, 1.seconds, 3);
    Meter spender;
    enforce(spender.take(once, now, 3) && spender.take(once, now + 1.days).retryAfter
            == Duration.max);
    foreach (per; [Duration.zero, -5.seconds, Duration.min])
        assertThrown(Rate(1, per, 1));
}

// A change of policy keeps what was spent.
unittest
{
    import core.time : hours, msecs, seconds;

    immutable now = MonoTime.zero + 3.seconds;
    immutable small = Rate(1, 1.seconds, 10), large = Rate(700, 1.hours, 100);
    Meter meter;
    enforce(meter.take(small, now, 10));
    meter.change(small, large, now);
    enforce(!meter.take(large, now, 91) && meter.take(large, now, 90));

    // Back under the small burst, the hundred spent units come back at one per second.
    meter.change(large, small, now);
    immutable refused = meter.take(small, now);
    enforce(!refused && refused.retryAfter == 91.seconds);
    enforce(!meter.take(small, now + 90_999.msecs) && meter.take(small, now + 91.seconds));

    // Neither a closed policy nor one without repayment wipes the debt.
    foreach (closed; [Rate.init, Rate(0, 1.seconds, 0)])
    {
        Meter subject;
        enforce(subject.take(small, now, 10));
        subject.change(small, closed, now);
        enforce(!subject.take(closed, now) && !subject.idle(closed, now + 1.hours));
        subject.change(closed, small, now + 1.hours);
        enforce(!subject.take(small, now + 1.hours) && subject.take(small, now + 1.hours + 1
                .seconds));
    }

    // A balance beyond 63 bits saturates.
    immutable vast = Rate(1, 1.hnsecs, long.max), slow = Rate(1, Duration.max, 1);
    Meter heavy;
    enforce(heavy.take(vast, now, long.max));
    heavy.change(vast, slow, now);
    enforce(!heavy.take(slow, now) && heavy.take(slow, now).retryAfter > Duration.zero);
}

// Several limits are charged together or not at all.
unittest
{
    import core.time : seconds;

    immutable now = MonoTime.zero + 3.seconds;
    immutable personal = Rate(1, 1.seconds, 2), global = Rate(10, 1.seconds, 3);
    Meter[string] users;
    Meter total;
    Admission request(string name, MonoTime at)
    {
        return takeAll([
            Charge(&users.require(name, Meter.init), personal),
            Charge(&total, global)
        ], at);
    }

    enforce(request("a", now) && request("a", now) && !request("a", now));
    // The refusal of the user did not spend the last unit of the service.
    enforce(request("b", now));
    immutable refused = request("b", now);
    enforce(!refused && refused.retryAfter == 100.hnsecs * 10_000);
    // Both limits refuse, and the answer waits for the slower one.
    enforce(request("a", now).retryAfter == 1.seconds);
    enforce(!request("a", now + 1.seconds - 1.hnsecs) && request("a", now + 1.seconds));
    enforce(takeAll(null, now));
    enforce(takeAll([Charge(&total, global, 4)], now).retryAfter == Duration.max);
}

// A repeated meter is refused wherever it appears, and nobody pays for the request.
unittest
{
    import core.time : seconds;

    immutable now = MonoTime.zero + 3.seconds;
    immutable single = Rate(1, 1.seconds, 1), ample = Rate(1, 1.seconds, 9);
    Meter first, second;
    foreach (policy; [single, ample])
    {
        immutable adjacent = takeAll([
            Charge(&first, policy), Charge(&first, policy)
        ], now);
        immutable apart = takeAll([
            Charge(&first, policy), Charge(&second, policy),
            Charge(&first, policy)
        ], now);
        enforce(!adjacent && adjacent.retryAfter == Duration.max);
        enforce(!apart && apart.retryAfter == Duration.max);
        enforce(first.idle(policy, now) && second.idle(policy, now));
    }
    enforce(takeAll([Charge(&first, single), Charge(&second, single)], now));
    enforce(!first.idle(single, now) && !second.idle(single, now));
}

// The converted debt is the exact one, rounded against the subject and never beyond 63 bits.
unittest
{
    import std.algorithm : min;
    import std.bigint : BigInt;
    import std.random : Random, uniform;

    auto random = Random(5);
    foreach (_; 0 .. 5000)
    {
        Rate policy()
        {
            return Rate(uniform!uint(random),
                    hnsecs(1 + (uniform!ulong(random) >> uniform(2, 63, random))), 0);
        }

        immutable from = policy(), to = policy();
        Meter meter;
        meter.debt = uniform!ulong(random) >> uniform(1, 64, random);
        immutable exact = (BigInt(meter.debt) * to.cost + from.cost - 1) / from.cost;
        meter.change(from, to, MonoTime.zero);
        enforce(meter.debt == min(exact, BigInt(long.max)));
    }
}

// Compare every answer with an exact token bucket in arbitrary precision.
unittest
{
    import core.time : seconds;
    import std.algorithm : min;
    import std.bigint : BigInt;
    import std.random : Random, uniform;

    auto random = Random(7);
    ulong magnitude(uint bits)
    {
        return uniform!ulong(random) >> uniform(64 - bits, 64, random) | 1;
    }

    foreach (trial; 0 .. 3000)
    {
        immutable count = magnitude(40), burst = magnitude(24);
        immutable per = hnsecs(magnitude(36));
        immutable rate = Rate(count, per, burst);
        enforce(rate.burst == burst);

        // One unit is worth `per` and each 100 ns adds `count`.
        immutable full = BigInt(burst) * per.total!"hnsecs";
        BigInt bucket = full;
        Meter meter;
        auto now = MonoTime.zero + 1000.seconds;

        foreach (step; 0 .. 60)
        {
            immutable pause = hnsecs(uniform(0, 4, random) ? magnitude(30) : 0);
            now += pause;
            bucket = min(full, bucket + BigInt(count) * pause.total!"hnsecs");
            immutable units = uniform(0, 8, random) ? 1 + magnitude(24) % burst : burst + 1;
            immutable price = BigInt(units) * per.total!"hnsecs";
            immutable admission = meter.take(rate, now, units);
            enforce(admission.granted == (units <= burst && price <= bucket));
            enforce(meter.idle(rate, now) == (!admission && bucket == full));

            if (admission)
            {
                enforce(admission.retryAfter == Duration.zero);
                bucket -= price;
            }
            else if (units > burst)
                enforce(admission.retryAfter == Duration.max);
            else
            {
                immutable wait = admission.retryAfter.total!"hnsecs";
                enforce(bucket + BigInt(count) * wait >= price);
                enforce(bucket + BigInt(count) * (wait - 1) < price);
            }
        }
    }
}
