//! Blind tests: how a byte stream is cut into `bb_term_input` calls must not
//! change what REP (`CSI Ps b`) repeats.
//!
//! REP repeats the preceding GRAPHIC character. U+0080..=U+009F are C1
//! controls (UTF-8: 0xC2 then 0x80..=0x9F), not graphic characters, so a C1
//! between a graphic character and a REP must have the same effect on the
//! screen whether the stream arrives in one call, cut between the C1's two
//! UTF-8 bytes, or one byte per call.
//!
//! Written without reading the implementation; contract taken from the task
//! statement, `BBCore.h` and the sibling suites.
//!
//! Cost: every terminal is 80x24 with 100 lines of scrollback, is fed under
//! 32 bytes and is freed before the next one is built. The largest test
//! builds 32 code points x 3 REP counts x 3 deliveries = 288 terminals; the
//! file builds 894 in total. No sleeps, no replies, nothing time-dependent.

use blackbird_core::*;
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};

const COLS: u16 = 80;
const ROWS: u16 = 24;
const SCROLLBACK: u32 = 100;

const WIDE: &str = "\u{4f60}";
const EMOJI: &str = "\u{1F44D}";

unsafe extern "C" fn on_event(ev: BBEvent, ctx: *mut c_void) {
    if ev.kind as u32 == BBEventKind::Fatal as u32 {
        (*(ctx as *const AtomicBool)).store(true, Ordering::SeqCst);
    }
}

/// Viewport text after feeding `chunks` to a fresh terminal, one
/// `bb_term_input` call per chunk. Panics if the core reports `Fatal`.
fn deliver<'a>(chunks: impl IntoIterator<Item = &'a [u8]>) -> String {
    // Boxed so the address handed to the C callback stays stable.
    let fatal = Box::new(AtomicBool::new(false));
    unsafe {
        let term = bb_term_new(COLS, ROWS, SCROLLBACK);
        assert!(!term.is_null(), "bb_term_new returned null");
        bb_term_set_event_cb(
            term,
            Some(on_event),
            &*fatal as *const AtomicBool as *mut c_void,
        );
        for chunk in chunks {
            if !chunk.is_empty() {
                bb_term_input(term, chunk.as_ptr(), chunk.len());
            }
        }
        let s = bb_term_text_range(term, 0, 0, (ROWS as i32) - 1, COLS - 1, 0);
        let text = if s.is_null() {
            None
        } else {
            let bytes = if (*s).bytes.is_null() || (*s).len == 0 {
                Vec::new()
            } else {
                std::slice::from_raw_parts((*s).bytes, (*s).len).to_vec()
            };
            bb_string_release(s);
            Some(String::from_utf8_lossy(&bytes).into_owned())
        };
        bb_term_free(term);
        assert!(
            !fatal.load(Ordering::SeqCst),
            "the core reported a Fatal event"
        );
        text.expect("bb_term_text_range returned null")
    }
}

/// The three deliveries of one stream: one call, two calls cut at `cut`, and
/// one byte per call.
#[derive(Debug)]
struct Three {
    whole: String,
    split: String,
    bytewise: String,
}

impl Three {
    fn of(stream: &[u8], cut: usize) -> Three {
        assert!(cut > 0 && cut < stream.len(), "cut {cut} is not inside");
        Three {
            whole: deliver([stream]),
            split: deliver([&stream[..cut], &stream[cut..]]),
            bytewise: deliver(stream.chunks(1)),
        }
    }

    fn agree(&self) -> bool {
        self.whole == self.split && self.whole == self.bytewise
    }

    fn show(&self) -> String {
        format!(
            "    whole:    {:?}\n    split:    {:?}\n    bytewise: {:?}",
            self.whole.trim_end(),
            self.split.trim_end(),
            self.bytewise.trim_end()
        )
    }
}

/// The first row of a viewport text.
fn first_row(text: &str) -> &str {
    text.split(['\r', '\n']).next().unwrap_or("")
}

fn rep(count: u32) -> String {
    format!("\x1b[{count}b")
}

/// For every C1 code point: `"ab" + graphic + utf8(c1) + CSI count b + "Z\r\n"`
/// must give the same viewport text whole, cut between the C1's two UTF-8
/// bytes, and bytewise. Returns a description naming every failing code
/// point, with the three texts of the first; `None` when all 32 agree.
fn c1_before_rep_report(graphic: &str, count: u32) -> Option<String> {
    let mut failing = Vec::new();
    let mut first: Option<String> = None;
    let mut whole_rows = std::collections::BTreeMap::<String, Vec<String>>::new();
    for cp in 0x80u32..=0x9F {
        let c1 = char::from_u32(cp).unwrap();
        let mut c1_utf8 = [0u8; 4];
        let c1_bytes = c1.encode_utf8(&mut c1_utf8).as_bytes();
        assert_eq!(c1_bytes, [0xC2, cp as u8], "U+{cp:04X} is 0xC2 0x{cp:02X}");

        let prefix = format!("ab{graphic}");
        let mut stream = prefix.clone().into_bytes();
        stream.extend_from_slice(c1_bytes);
        stream.extend_from_slice(rep(count).as_bytes());
        stream.extend_from_slice(b"Z\r\n");

        let got = Three::of(&stream, prefix.len() + 1);
        let want_row = format!("ab{}Z", graphic.repeat(count as usize + 1));
        if first_row(&got.whole) != want_row {
            failing.push(format!("U+{cp:04X} (row)"));
            first.get_or_insert_with(|| {
                format!(
                    "U+{cp:04X}, stream \"{}\": the row should read {want_row:?}:\n{}",
                    stream.escape_ascii(),
                    got.show()
                )
            });
        }
        whole_rows
            .entry(first_row(&got.whole).to_string())
            .or_default()
            .push(format!("U+{cp:04X}"));
        if !got.agree() {
            failing.push(format!("U+{cp:04X}"));
            first.get_or_insert_with(|| {
                format!(
                    "first failure U+{cp:04X}, stream \"{}\", cut between 0xC2 and 0x{cp:02X}:\n{}",
                    stream.escape_ascii(),
                    got.show()
                )
            });
        }
    }
    // Informational only: what the one-call delivery shows, per code point.
    for (row, cps) in &whole_rows {
        eprintln!(
            "graphic {graphic:?}, REP {count}: one-call first row {row:?} for {} code point(s): {}",
            cps.len(),
            cps.join(" ")
        );
    }
    if failing.is_empty() {
        return None;
    }
    Some(format!(
        "graphic {graphic:?}, REP {count}: {} of 32 C1 code points give a screen that depends on \
         how the stream is cut into bb_term_input calls: {}\n  {}",
        failing.len(),
        failing.join(" "),
        first.unwrap_or_default()
    ))
}

/// `c1_before_rep_report` must find nothing for any of `counts`; every
/// failing count is reported in the one assertion.
#[track_caller]
fn assert_c1_before_rep_is_delivery_invariant(graphic: &str, counts: &[u32]) {
    let failures: Vec<String> = counts
        .iter()
        .filter_map(|&count| c1_before_rep_report(graphic, count))
        .collect();
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

// ---------- C1 between the graphic character and REP -----------------

#[test]
fn c1_between_ascii_and_rep_2_is_delivery_invariant() {
    assert_c1_before_rep_is_delivery_invariant("@", &[2]);
}

#[test]
fn c1_between_ascii_and_rep_1_or_5_is_delivery_invariant() {
    assert_c1_before_rep_is_delivery_invariant("@", &[1, 5]);
}

#[test]
fn c1_between_wide_character_and_rep_is_delivery_invariant() {
    assert_c1_before_rep_is_delivery_invariant(WIDE, &[1, 2, 5]);
}

#[test]
fn c1_between_emoji_and_rep_is_delivery_invariant() {
    assert_c1_before_rep_is_delivery_invariant(EMOJI, &[1, 2, 5]);
}

// ---------- controls --------------------------------------------------

/// No C1 at all: the graphic character is the preceding graphic character,
/// so it appears n + 1 times, however the stream is cut.
#[test]
fn control_rep_directly_after_the_graphic_character_repeats_it_in_every_delivery() {
    let mut problems = Vec::new();
    for graphic in ["@", WIDE, EMOJI] {
        for count in [1u32, 2, 5] {
            let prefix = format!("ab{graphic}");
            let stream = format!("{prefix}{}Z\r\n", rep(count)).into_bytes();
            let got = Three::of(&stream, prefix.len());
            let want = format!("ab{}Z", graphic.repeat(count as usize + 1));
            let seen = got.whole.matches(graphic).count();
            if !got.agree() || seen != count as usize + 1 || first_row(&got.whole) != want {
                problems.push(format!(
                    "graphic {graphic:?}, REP {count}, stream \"{}\": want first row {want:?} \
                     ({} x {graphic:?}) in all three, one-call text has {seen}:\n{}",
                    stream.escape_ascii(),
                    count + 1,
                    got.show()
                ));
            }
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

/// A printable two-byte character IS the preceding graphic character, also
/// when its two bytes arrive in different calls.
#[test]
fn control_two_byte_printable_cut_between_its_bytes_is_repeated_by_rep() {
    let stream = "ab\u{e9}\x1b[2b".as_bytes();
    assert_eq!(&stream[2..4], [0xC3, 0xA9]);
    let got = Three::of(stream, 3);
    let rows = [
        first_row(&got.whole),
        first_row(&got.split),
        first_row(&got.bytewise),
    ];
    assert!(
        got.agree() && rows.iter().all(|r| *r == "ab\u{e9}\u{e9}\u{e9}"),
        "stream \"{}\" cut between 0xC3 and 0xA9: want first row \"ab\u{e9}\u{e9}\u{e9}\" in all \
         three deliveries:\n{}",
        stream.escape_ascii(),
        got.show()
    );
}
