//! Constant RGBA8 input with positive alpha. Assume in-bounds footprints,
//! exact zero operations and finite normal nonzero results rounded to nearest
//! in binary32. All relative error bounds count units of u = 2^-24.
const one: u64 = 1 << 24;
const max_axis = 16_384;

fn ceilRatio(a: u64, b: u64) u64 {
    return (a + b - 1) / b;
}

// Compose factors with relative errors bounded by a*u and b*u.
fn combine(a: u64, b: u64) u64 {
    return a + b + ceilRatio(a * b, one);
}

// Bound |(1+x)/(1+y) - 1| by (|x|+|y|)/(1-|y|), then round.
fn divide(a: u64, b: u64) !u64 {
    if (b >= one) return error.NonPositiveAlphaBound;
    return combine(ceilRatio((a + b) * one, one - b), 1);
}

fn checkPack(bound: u64) !void {
    // The byte error must stay below 1/2 including rounding the +0.5.
    // The first term alone then ensures the biased value is below 256.
    if (255 * bound + 256 >= one / 2) return error.ResampleByteError;
}

fn areaSum() !u64 {
    // Scale each axis's overlaps to [left, 1, ..., 1, right].
    // For exact partial sums S_k, 2*sum(S_k) <= (n+2)*S_n is affine
    // in the two ends. Check all four vertices for each n. For n=1
    // it reduces to 2*S_1 <= 3*S_1.
    for (0..2) |left| {
        var prefix: u64 = left;
        var sum: u64 = left;
        for (2..max_axis + 1) |n| {
            for (0..2) |right| {
                const total = prefix + right;
                if (2 * (sum + total) > (n + 2) * total) return error.AreaPrefixBound;
            }
            prefix += 1;
            sum += prefix;
        }
    }
    // With input relative error e, accumulated rounding alone satisfies
    // E_k <= (1+u)*E_(k-1) + u*(1+e)*S_k. Use (1+u)^n <= 1/(1-n*u)
    // and the prefix bound. combine accounts for e and the factor 1+e.
    return ceilRatio((max_axis + 2) * one, 2 * (one - max_axis));
}

fn gamma(operations: u64) u64 {
    return ceilRatio(operations * one, one - operations);
}

pub fn prove() !void {
    // Horizontal integer alpha products and all their partial sums are exact.
    if (2 * max_axis * 255 > one) return error.InexactHorizontalAlpha;
    const sum = try areaSum();
    const axis = combine(1, sum); // one product followed by a sum
    const alpha = axis; // only the vertical pass rounds
    const rgb = combine(axis, axis);
    try checkPack(try divide(rgb, alpha));
    const norm = try divide(0, 1); // 0.25 / f32(width * height)
    try checkPack(combine(combine(alpha, norm), 1));

    // Take the stored f32 fractions as exact numbers in [0,1]. The four
    // ideal weights sum to one. Each nonnegative term sees at most two
    // rounded complements, a weight product, an alpha product, two levels
    // of addition and, for the numerator only, one color product.
    try checkPack(gamma(6));
    try checkPack(try divide(gamma(7), gamma(6)));
}
