//! Blind tests: an OSC colour query left unterminated is ended by the next
//! ESC, and its reply must be written before any event caused by bytes after
//! that ESC (a Bell in particular), however the stream is cut into
//! `bb_term_input` calls.
//!
//! Written without reading the implementation. Cost: 80x24 terminals with
//! 1000 lines of scrollback, one at a time, each fed under 32 bytes; about
//! 25 terminals per stream and under 500 per test.

use blackbird_core::*;
use std::ffi::c_void;
use std::fmt;
use std::sync::Mutex;

const COLS: u16 = 80;
const ROWS: u16 = 24;
const SCROLLBACK: u32 = 1000;

const OSC10: &[u8] = b"\x1b]10;rgb:";
const OSC11: &[u8] = b"\x1b]11;rgb:";
const OSC12: &[u8] = b"\x1b]12;rgb:";
const OSC4_1: &[u8] = b"\x1b]4;1;rgb:";

#[derive(Clone, PartialEq, Eq)]
struct Ev {
    bell: bool,
    payload: Vec<u8>,
}

impl Ev {
    fn is_bell(&self) -> bool {
        self.bell
    }

    fn is_write(&self) -> bool {
        !self.bell
    }
}

impl fmt::Debug for Ev {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let kind = if self.bell { "Bell" } else { "PtyWrite" };
        if self.bell && self.payload.is_empty() {
            write!(f, "{kind}")
        } else {
            write!(f, "{kind}(\"{}\")", self.payload.escape_ascii())
        }
    }
}

type Sink = Mutex<Vec<Ev>>;

/// Records `PtyWrite` and `Bell` events only.
unsafe extern "C" fn cb(ev: BBEvent, ctx: *mut c_void) {
    let kind = ev.kind as u32;
    let bell = kind == BBEventKind::Bell as u32;
    if !bell && kind != BBEventKind::PtyWrite as u32 {
        return;
    }
    let payload = if ev.len > 0 && !ev.payload.is_null() {
        std::slice::from_raw_parts(ev.payload, ev.len).to_vec()
    } else {
        Vec::new()
    };
    let sink = &*(ctx as *const Sink);
    sink.lock().unwrap().push(Ev { bell, payload });
}

#[derive(Clone, Copy)]
enum Step<'a> {
    Feed(&'a [u8]),
    Clear,
}

/// Run `steps` against a fresh terminal with colour replies enabled.
fn run(steps: &[Step]) -> Vec<Ev> {
    let sink: Box<Sink> = Box::default();
    let term = unsafe { bb_term_new(COLS, ROWS, SCROLLBACK) };
    assert!(!term.is_null(), "bb_term_new returned null");
    unsafe {
        bb_term_set_event_cb(term, Some(cb), &*sink as *const Sink as *mut c_void);
        bb_term_set_color_query_enabled(term, 1);
        bb_term_set_named_color(term, 1, 0xB3261E);
        bb_term_set_named_color(term, 256, 0x2B3A4C);
        bb_term_set_named_color(term, 257, 0xF5F0E1);
        bb_term_set_named_color(term, 258, 0x336699);
        for step in steps {
            match *step {
                Step::Feed(bytes) if !bytes.is_empty() => {
                    bb_term_input(term, bytes.as_ptr(), bytes.len());
                }
                Step::Feed(_) => {}
                Step::Clear => bb_term_clear_all(term),
            }
        }
        bb_term_free(term);
    }
    let events = sink.lock().unwrap().clone();
    events
}

/// One call, one byte per call, and every two-way cut.
fn deliveries(stream: &[u8]) -> Vec<(String, Vec<&[u8]>)> {
    let mut out = vec![
        ("whole".to_string(), vec![stream]),
        ("bytewise".to_string(), stream.chunks(1).collect()),
    ];
    for cut in 1..stream.len() {
        out.push((
            format!("cut at {cut}"),
            vec![&stream[..cut], &stream[cut..]],
        ));
    }
    out
}

fn positions(events: &[Ev], pred: impl Fn(&Ev) -> bool) -> Vec<usize> {
    (0..events.len()).filter(|&i| pred(&events[i])).collect()
}

/// Every delivery of `stream` must satisfy `verdict`; otherwise a report
/// naming the stream, each failing delivery and its events.
fn check_stream(stream: &[u8], verdict: impl Fn(&[Ev]) -> Result<(), String>) -> Option<String> {
    let all = deliveries(stream);
    let mut failures = Vec::new();
    for (label, chunks) in &all {
        let steps: Vec<Step> = chunks.iter().map(|c| Step::Feed(c)).collect();
        let events = run(&steps);
        if let Err(why) = verdict(&events) {
            failures.push(format!("  [{label}] {why}; events: {events:?}"));
        }
    }
    if failures.is_empty() {
        return None;
    }
    Some(format!(
        "stream \"{}\": {} of {} deliveries fail\n{}",
        stream.escape_ascii(),
        failures.len(),
        all.len(),
        failures.join("\n")
    ))
}

#[track_caller]
fn assert_no_reports(reports: Vec<String>) {
    assert!(
        reports.is_empty(),
        "{} stream(s) fail:\n{}",
        reports.len(),
        reports.join("\n")
    );
}

/// The first `heads.len()` PtyWrites are the colour replies in order,
/// exactly `extra` more PtyWrites exist, and the single Bell comes after the
/// last colour reply.
fn replies_then_one_bell(events: &[Ev], heads: &[&[u8]], extra: usize) -> Result<(), String> {
    let writes = positions(events, Ev::is_write);
    let bells = positions(events, Ev::is_bell);
    if writes.len() != heads.len() + extra {
        return Err(format!(
            "want {} PtyWrite(s), got {}",
            heads.len() + extra,
            writes.len()
        ));
    }
    for (i, head) in heads.iter().enumerate() {
        if !events[writes[i]].payload.starts_with(head) {
            return Err(format!(
                "PtyWrite #{} must start with \"{}\"",
                i + 1,
                head.escape_ascii()
            ));
        }
    }
    if bells.len() != 1 {
        return Err(format!("want exactly 1 Bell, got {}", bells.len()));
    }
    if bells[0] < writes[heads.len() - 1] {
        return Err("the Bell precedes the colour reply".to_string());
    }
    Ok(())
}

fn cat(parts: &[&[u8]]) -> Vec<u8> {
    parts.concat()
}

#[test]
fn unterminated_osc10_reply_precedes_the_bell_after_the_following_sequence() {
    let mut reports = Vec::new();
    for seq in [
        &b"\x1b[m"[..],
        b"\x1b[0m",
        b"\x1b[1;31m",
        b"\x1b[H",
        b"\x1b[5;5H",
        b"\x1b[K",
        b"\x1b[2J",
        b"\x1b[A",
        b"\x1b[3B",
        b"\x1b[r",
        b"\x1b[5;10r",
        b"\x1b[?25h",
        b"\x1b[c",
        b"\x1b[6n",
        b"\x1b7",
        b"\x1bM",
        b"\x1b(B",
    ] {
        let extra = usize::from(seq == b"\x1b[c" || seq == b"\x1b[6n");
        let stream = cat(&[b"\x1b]10;?", seq, b"\x07"]);
        reports.extend(check_stream(&stream, |ev| {
            replies_then_one_bell(ev, &[OSC10], extra)
        }));
    }
    assert_no_reports(reports);
}

#[test]
fn unterminated_osc11_osc12_osc4_reply_precedes_the_bell_after_the_following_sequence() {
    let mut reports = Vec::new();
    for (query, head) in [
        (&b"\x1b]11;?"[..], OSC11),
        (b"\x1b]12;?", OSC12),
        (b"\x1b]4;1;?", OSC4_1),
    ] {
        for seq in [&b"\x1b[m"[..], b"\x1b[H"] {
            let stream = cat(&[query, seq, b"\x07"]);
            reports.extend(check_stream(&stream, |ev| {
                replies_then_one_bell(ev, &[head], 0)
            }));
        }
    }
    assert_no_reports(reports);
}

#[test]
fn junk_byte_between_esc_and_the_osc_introducer_keeps_the_reply_before_the_bell() {
    let mut reports = Vec::new();
    for junk in [0x00u8, 0x7F, 0x80] {
        let stream = cat(&[b"\x1b", &[junk], b"]10;?\x1b[m\x07"]);
        reports.extend(check_stream(&stream, |ev| {
            replies_then_one_bell(ev, &[OSC10], 0)
        }));
    }
    assert_no_reports(reports);
}

#[test]
fn bel_between_esc_and_the_osc_introducer_rings_once_before_and_once_after_the_reply() {
    let report = check_stream(b"\x1b\x07]10;?\x1b[m\x07", |events| {
        let writes = positions(events, Ev::is_write);
        let bells = positions(events, Ev::is_bell);
        if writes.len() != 1 || !events[writes[0]].payload.starts_with(OSC10) {
            return Err("want exactly 1 PtyWrite, the OSC 10 reply".to_string());
        }
        if bells.len() != 2 {
            return Err(format!("want exactly 2 Bells, got {}", bells.len()));
        }
        if !(bells[0] < writes[0] && writes[0] < bells[1]) {
            return Err("the colour reply must sit between the two Bells".to_string());
        }
        Ok(())
    });
    assert_no_reports(report.into_iter().collect());
}

#[test]
fn two_unterminated_queries_reply_in_order_before_the_bell() {
    let report = check_stream(b"\x1b]10;?\x1b]11;?\x1b[m\x07", |ev| {
        replies_then_one_bell(ev, &[OSC10, OSC11], 0)
    });
    assert_no_reports(report.into_iter().collect());
}

/// `head`, `bb_term_clear_all`, then `tail` in one call and bytewise. Exactly
/// one Bell; an OSC 10 reply, if any, precedes it. Prints what was observed.
#[track_caller]
fn check_clear_case(name: &str, head: &[u8], tail: &[u8]) {
    let mut failures = Vec::new();
    for (label, chunks) in [
        ("tail whole", vec![tail]),
        ("tail bytewise", tail.chunks(1).collect::<Vec<_>>()),
    ] {
        let mut steps = vec![Step::Feed(head), Step::Clear];
        steps.extend(chunks.iter().map(|c| Step::Feed(c)));
        let events = run(&steps);
        let replies = positions(&events, |e| e.is_write() && e.payload.starts_with(OSC10));
        let bells = positions(&events, Ev::is_bell);
        let observed = if replies.is_empty() {
            "no colour reply"
        } else {
            "colour reply produced"
        };
        eprintln!("{name} [{label}]: {observed}; events: {events:?}");
        let why = if bells.len() != 1 {
            format!("want exactly 1 Bell, got {}", bells.len())
        } else if replies.len() != 1 {
            format!("want exactly 1 colour reply, got {}", replies.len())
        } else if replies.iter().any(|&r| r > bells[0]) {
            "the colour reply comes after the Bell".to_string()
        } else {
            continue;
        };
        failures.push(format!("  [{label}] {why}; events: {events:?}"));
    }
    assert!(
        failures.is_empty(),
        "\"{}\" | bb_term_clear_all | \"{}\":\n{}",
        head.escape_ascii(),
        tail.escape_ascii(),
        failures.join("\n")
    );
}

#[test]
fn clear_all_inside_an_open_query_never_puts_a_reply_after_the_bell() {
    check_clear_case("case 5", b"\x1b]10;?", b"\x00\x1b[m\x07");
}

#[test]
fn clear_all_after_a_lone_esc_never_puts_a_reply_after_the_bell() {
    check_clear_case("case 6", b"\x1b", b"]10;?\x1b[m\x07");
}

/// Control: a terminated query followed directly by a CPR request.
#[test]
fn terminated_query_then_cpr_replies_in_stream_order() {
    let report = check_stream(b"\x1b]10;?\x07\x1b[6n", |events| {
        let writes = positions(events, Ev::is_write);
        if writes.len() != 2 || events.len() != 2 {
            return Err("want exactly 2 PtyWrites and no Bell".to_string());
        }
        if !events[0].payload.starts_with(OSC10) {
            return Err("the first PtyWrite must be the OSC 10 reply".to_string());
        }
        if events[1].payload != b"\x1b[1;1R" {
            return Err("the second PtyWrite must be the CPR \"\\x1b[1;1R\"".to_string());
        }
        Ok(())
    });
    assert_no_reports(report.into_iter().collect());
}
