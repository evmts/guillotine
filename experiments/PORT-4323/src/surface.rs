//! Exact cost of one Base transaction as a function of the fee state.
//!
//! No EVM and no dependency: integer arithmetic over seven numbers. Rules are those of
//! the comparator's spec (Karst/Denim: Fjord L1 data fee, Jovian operator fee).

/// The fee inputs that change from block to block.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct FeeState {
    pub base_fee: u64,
    pub l1_base_fee: u64,
    pub blob_base_fee: u64,
    pub operator_constant: u64,
    pub l1_base_fee_scalar: u32,
    pub blob_base_fee_scalar: u32,
    pub operator_scalar: u32,
}

/// Wei the sender pays, by destination vault.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Split {
    pub priority: u128,
    pub base: u128,
    pub l1: u128,
    pub operator: u128,
}

impl Split {
    pub fn total(&self) -> Result<u128, Reject> {
        self.priority
            .checked_add(self.base)
            .and_then(|n| n.checked_add(self.l1))
            .and_then(|n| n.checked_add(self.operator))
            .ok_or(Reject::Overflow)
    }
}

/// Why a block with this fee state could not include the transaction.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reject {
    /// `max_fee` is below the L2 base fee.
    BaseFeeAboveCap,
    /// The sender cannot cover value plus the worst-case fee.
    Unaffordable,
    /// The amount does not fit in 128 bits. Never reported as a price.
    Overflow,
}

/// Fee-independent facts about one transaction. `lift::lift` derives them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Surface {
    pub gas_used: u64,
    pub gas_limit: u64,
    pub max_fee: u64,
    pub tip: u64,
    pub value: u128,
    pub balance: u128,
    /// Fjord compressed-size estimate, in hundredths of the protocol's 1e-6 byte unit.
    /// The estimate is always a multiple of 100, so this loses nothing.
    size: u64,
}

const SIZE_UNIT: u64 = 100;
const L1_DIVISOR: u128 = 10_000_000_000; // 1e12 / SIZE_UNIT

impl Surface {
    /// `estimate` is the Fjord size estimate scaled by 1e6. `None` if it breaks the
    /// multiple-of-100 property or `gas_used` exceeds `gas_limit`.
    pub fn new(
        gas_used: u64,
        gas_limit: u64,
        max_fee: u64,
        tip: u64,
        value: u128,
        balance: u128,
        estimate: u64,
    ) -> Option<Self> {
        if !estimate.is_multiple_of(SIZE_UNIT) || estimate == 0 || gas_used > gas_limit {
            return None;
        }
        Some(Self {
            gas_used,
            gas_limit,
            max_fee,
            tip,
            value,
            balance,
            size: estimate / SIZE_UNIT,
        })
    }

    /// Floor of `size * scaled / 1e10`. Splitting `scaled` keeps every product exact:
    /// scaled < 2^101, so quotient * size < 2^68 * 2^64 only for sizes no transaction
    /// can have; that case is reported, not wrapped.
    #[inline]
    fn l1_fee(&self, scaled: u128) -> Result<u128, Reject> {
        if let Ok(small) = u64::try_from(scaled) {
            let (whole, part) = (small / L1_DIVISOR as u64, small % L1_DIVISOR as u64);
            // part < 1e10 < 2^34, so the product fits u64 for size < 2^30 (a 100 kB tx).
            if self.size < 1 << 30 {
                let rest = part * self.size / L1_DIVISOR as u64;
                return Ok(u128::from(whole) * u128::from(self.size) + u128::from(rest));
            }
        }
        let size = u128::from(self.size);
        (scaled / L1_DIVISOR)
            .checked_mul(size)
            .and_then(|whole| whole.checked_add(scaled % L1_DIVISOR * size / L1_DIVISOR))
            .ok_or(Reject::Overflow)
    }

    #[inline]
    fn scaled(state: &FeeState) -> u128 {
        // < 2^4 * 2^64 * 2^32 + 2^64 * 2^32 < 2^101
        16 * u128::from(state.l1_base_fee) * u128::from(state.l1_base_fee_scalar)
            + u128::from(state.blob_base_fee) * u128::from(state.blob_base_fee_scalar)
    }

    #[inline]
    fn operator_fee(state: &FeeState, gas: u64) -> Result<u128, Reject> {
        // gas * scalar < 2^96, times 100 < 2^103.
        Ok(u128::from(gas) * u128::from(state.operator_scalar) * 100
            + u128::from(state.operator_constant))
    }

    /// Exact cost, or the reason a block at `state` would reject the transaction.
    #[inline]
    pub fn cost(&self, state: &FeeState) -> Result<Split, Reject> {
        if self.max_fee < state.base_fee {
            return Err(Reject::BaseFeeAboveCap);
        }
        let l1 = self.l1_fee(Self::scaled(state))?;
        if self.reserve(state, l1)? > self.balance {
            return Err(Reject::Unaffordable);
        }
        // max_fee >= base_fee, so the room left under the cap bounds the paid tip.
        let tip = self.tip.min(self.max_fee - state.base_fee);
        let gas = u128::from(self.gas_used);
        Ok(Split {
            priority: gas * u128::from(tip),
            base: gas * u128::from(state.base_fee),
            l1,
            operator: Self::operator_fee(state, self.gas_used)?,
        })
    }

    /// Balance the protocol demands before execution (gas limit at the fee cap).
    #[inline]
    fn reserve(&self, state: &FeeState, l1: u128) -> Result<u128, Reject> {
        (u128::from(self.gas_limit) * u128::from(self.max_fee))
            .checked_add(self.value)
            .and_then(|n| n.checked_add(l1))
            .and_then(|n| n.checked_add(Self::operator_fee(state, self.gas_limit).ok()?))
            .ok_or(Reject::Overflow)
    }

    /// Highest L1 blob base fee at which this transaction is still accepted, all else as
    /// in `state`. Solved, not searched. `None` if no blob fee makes it valid, or if the
    /// blob fee does not matter.
    pub fn max_blob_fee(&self, state: &FeeState) -> Option<u64> {
        if self.max_fee < state.base_fee || state.blob_base_fee_scalar == 0 {
            return None;
        }
        let fixed = self.reserve(state, 0).ok()?;
        let room = self.balance.checked_sub(fixed)?;
        // floor(size * scaled / D) <= room  <=>  size * scaled <= room * D + D - 1
        let top = room.checked_mul(L1_DIVISOR)?.checked_add(L1_DIVISOR - 1)?;
        let scaled = top / u128::from(self.size);
        let calldata = 16 * u128::from(state.l1_base_fee) * u128::from(state.l1_base_fee_scalar);
        let blob = scaled.checked_sub(calldata)? / u128::from(state.blob_base_fee_scalar);
        Some(u64::try_from(blob).unwrap_or(u64::MAX))
    }
}

/// Exact order statistics of a transaction's cost over a fee history.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Distribution {
    pub states: usize,
    pub rejected: usize,
    pub min: u64,
    pub p50: u64,
    pub p95: u64,
    pub p99: u64,
    pub max: u64,
}

/// `None` if no state accepts the transaction. `Err` if a cost overflows 64 bits
/// (18.4 ETH), so an absurd state cannot silently corrupt a percentile.
pub fn distribution(
    surface: &Surface,
    states: &[FeeState],
) -> Result<Option<Distribution>, Reject> {
    let mut costs = Vec::with_capacity(states.len());
    for state in states {
        match surface.cost(state) {
            Ok(split) => costs.push(u64::try_from(split.total()?).map_err(|_| Reject::Overflow)?),
            Err(Reject::Overflow) => return Err(Reject::Overflow),
            Err(_) => {}
        }
    }
    if costs.is_empty() {
        return Ok(None);
    }
    // Nearest-rank percentile.
    let mut rank = |percent: usize| {
        let i = (costs.len() * percent).div_ceil(100).max(1) - 1;
        *costs.select_nth_unstable(i).1
    };
    let (p50, p95, p99) = (rank(50), rank(95), rank(99));
    Ok(Some(Distribution {
        states: states.len(),
        rejected: states.len() - costs.len(),
        min: *costs.iter().min().unwrap(),
        p50,
        p95,
        p99,
        max: *costs.iter().max().unwrap(),
    }))
}
