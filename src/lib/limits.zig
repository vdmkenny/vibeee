//! The sizes this system has chosen for itself.
//!
//! A limit here is not a guess at what is enough: it is a budget. The machine
//! has 512 MB and a 630 MHz core, and every buffer sized "generously" is
//! memory a program cannot have. So a limit is set close enough to what is
//! actually needed that outgrowing it is an event.
//!
//! When one is reached, the first question is whether the thing that grew
//! should have: a table with room for nine services does not need a
//! sixteen-kilobyte buffer, it needs a file that is mostly not prose. Only
//! when the growth is real does the number double, and the comment says which
//! wall was hit. The build measures the shipped files against these, so
//! outgrowing one is a build that fails naming the file rather than a machine
//! that quietly starts fewer services than its table declares.

/// The service table, read in one go by init.
///
/// Doubled once from four kilobytes, which the shipped table outgrew at nine
/// services: the file is mostly the comments that say why each service exists
/// and where it sits in the boot, and those are worth their bytes on a
/// machine whose only documentation is on the machine. Eight leaves room for
/// a few more without inviting a file nobody reads.
pub const SERVICES_FILE_MAX = 8 * 1024;

/// How large the openers manifest may be, and how many programs may
/// declare themselves in it.
///
/// Smaller than the services file because a stanza is three short lines
/// against that one's eight, and a machine carrying sixteen programs that
/// open files is a machine with more programs than this one has.
pub const OPENERS_FILE_MAX = 4 * 1024;
pub const MAX_OPENERS = 16;

/// How many services init will run. Nine ship; the rest is room for a machine
/// that adds its own. Each costs a process, its address space and its
/// surfaces, so this is a budget rather than a maximum anybody should reach.
pub const MAX_SERVICES = 12;

/// How large a picture this system will decode.
///
/// The panel is 800 by 480 and the largest thing anybody puts on it is a
/// photograph off a card. Four thousand a side covers a twelve megapixel
/// camera, and the pixel count is what actually matters: at four bytes each,
/// sixteen megapixels is sixty-four megabytes of one program's memory, which
/// on a machine with five hundred is as much as one picture may have.
///
/// A real picture that hits this is a reason to ask whether it can be decoded
/// in strips before the number is doubled.
pub const IMAGE_SIDE_MAX = 4096;
pub const IMAGE_PIXELS_MAX = 16 * 1024 * 1024;

/// How many events one `wait_many` covers.
///
/// The desktop waits on the keyboard, the pointer, its children, its
/// clients, three settings domains, the network and its supervisor. The USB
/// service waits on its channel, each of up to eight host controllers (two
/// high speed and six companions on an ICH9, two and five on an AMD
/// southbridge), the serial service's pair, four volumes, the machine
/// waking and its supervisor. Each of those is a different kind of event
/// rather than one worth folding into another, and a process that cannot
/// wait on all of its reasons to wake has to poll instead.
///
/// The waiter array lives on a kernel stack while a thread is blocked, so
/// twenty of them is four hundred bytes there.
pub const MAX_WAIT_HANDLES = 20;

/// The most listeners one broadcast holds at once: every program on this
/// machine that watches one thing, the desktop, the services and a few
/// windows, with room to spare.
pub const BROADCAST_LISTENERS = 16;
