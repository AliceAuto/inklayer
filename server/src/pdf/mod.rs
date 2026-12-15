//! PDF read/write pipeline. Only this module is allowed to assemble PDF bytes.

pub mod appearance;
pub mod compactor;
pub mod geometry;
pub mod incremental;
pub mod ink_geom;
pub mod serializer;
pub mod source;
pub mod text;
