//! revm as an oracle of the GPU EVM: `executor` runs batches, `ffi` offers it to ref.zig, `format` reads and
//! writes the batch files of the command line program.

pub mod abi;
pub mod executor;
pub mod ffi;
pub mod format;
mod oracle;
