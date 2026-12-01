//! Moonpool's wire protocol: the framing and the JSON messages.
//!
//! The same frames run on the helper's unix socket (SPEC §3.2) and on the
//! guest's vsock (§3.5), so this crate is the one parser for both sides.

pub mod frame;
pub mod msg;

pub use frame::{
    read_frame, write_frame, Decoder, FrameError, FrameType, MAX_FRAME_LEN, MAX_PAYLOAD,
};
