//! The only surface Dart sees. Everything below this line is `novel-core`,
//! which knows nothing about Flutter and must stay that way.
//!
//! The decoded text lives here, in Rust, exactly once. Dart asks for a chapter
//! and gets back that chapter's paragraphs; it never holds the book. A 15 MB
//! novel handed to Dart is a 15 MB copy in the Dart heap, re-sliced on every
//! page turn, for no benefit.

use novel_core::book::{self, LineKind};
use novel_core::fingerprint::ParagraphStyle;
use novel_core::store::{self, BookRecord, ChapterRecord, Store};
use novel_core::{chapters, chunk, cleanup, decode, fingerprint, focus, genre, meta, pace, repair};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock, RwLock};

struct Loaded {
    /// The parsed structure returned to Flutter. Keeping it beside the text
    /// makes a second open cheap, while still allowing a full reload after the
    /// cache has deliberately been released.
    info: BookInfo,
    text: String,
    style: ParagraphStyle,
    /// Fixed wrap width when the file was hard-wrapped by its source. Paragraphs
    /// are rejoined at display time; the text and its offsets never change.
    hard_wrap: Option<usize>,
    chapters: Vec<book::Chapter>,
    /// Byte offsets of volume-header lines, so a chapter's paragraphs can name
    /// one when it falls inside their span.
    volume_starts: std::collections::HashSet<usize>,
}

fn cache() -> &'static RwLock<HashMap<String, Loaded>> {
    static C: OnceLock<RwLock<HashMap<String, Loaded>>> = OnceLock::new();
    C.get_or_init(Default::default)
}

pub(crate) fn store() -> &'static Mutex<Option<Store>> {
    static S: OnceLock<Mutex<Option<Store>>> = OnceLock::new();
    S.get_or_init(Default::default)
}

macro_rules! with_store {
    ($s:ident => $body:expr) => {{
        let mut guard = store().lock().unwrap();
        let $s = guard.as_mut().ok_or("数据库未初始化")?;
        $body.map_err(|e| format!("{e}"))
    }};
}

/// Called once at startup with a directory Flutter obtained from the platform.
/// Rust must not guess where an app may write: it differs on every OS, and on
/// Android and iOS it differs per install.
pub fn init_store(dir: String) -> Result<(), String> {
    let mut p = PathBuf::from(dir);
    std::fs::create_dir_all(&p).map_err(|e| format!("建目录失败: {e}"))?;
    p.push("library.db");
    let s = Store::open(&p).map_err(|e| format!("打开数据库失败: {e}"))?;
    *store().lock().unwrap() = Some(s);
    let _ = db_path().set(p);
    #[cfg(any(target_os = "ios", target_os = "android"))]
    adopt_books();
    Ok(())
}

/// On a phone the picker hands over a copy in the app's temporary folder,
/// which the system empties when it likes, and iOS moves the whole container
/// to a new path when the app is reinstalled. Either way the shelf would point
/// at nothing. Bring every such book into our own `books/` and repoint its row;
/// a book the user keeps anywhere else is left where it is.
#[cfg(any(target_os = "ios", target_os = "android"))]
fn adopt_books() {
    let Ok(dir) = data_dir() else { return };
    let ours = dir.join("books");
    // iOS: <container>/Library/Application Support; Android: <package>/files.
    let container = if cfg!(target_os = "ios") {
        dir.parent().and_then(|p| p.parent())
    } else {
        dir.parent()
    };
    let Some(container) = container.map(PathBuf::from) else { return };
    let temp = [container.join("tmp"), container.join("cache")];
    let plain = |p: &std::path::Path| {
        PathBuf::from(p.to_string_lossy().trim_start_matches("/private").to_string())
    };
    let temp: Vec<PathBuf> = temp.iter().map(|p| plain(p)).collect();

    let books = {
        let guard = store().lock().unwrap();
        let Some(s) = guard.as_ref() else { return };
        s.library().unwrap_or_default()
    };
    for b in books {
        let path = plain(std::path::Path::new(&b.path));
        // An earlier install's container: the same file under this one.
        let path = if path.exists() {
            path
        } else {
            let s = path.to_string_lossy();
            match s.find("/Containers/Data/Application/").and_then(|i| {
                let rest = &s[i + "/Containers/Data/Application/".len()..];
                rest.find('/').map(|j| rest[j..].to_string())
            }) {
                Some(inside) => {
                    let moved = PathBuf::from(format!(
                        "{}{}",
                        plain(&container).to_string_lossy(),
                        inside
                    ));
                    if !moved.exists() {
                        continue;
                    }
                    moved
                }
                None => continue,
            }
        };
        let target = if temp.iter().any(|t| path.starts_with(t)) {
            let Some(name) = path.file_name() else { continue };
            if std::fs::create_dir_all(&ours).is_err() {
                return;
            }
            let mut target = ours.join(name);
            let mut n = 2;
            while target.exists() {
                let stem = path.file_stem().unwrap_or_default().to_string_lossy();
                target = ours.join(format!("{stem} ({n}).txt"));
                n += 1;
            }
            if std::fs::copy(&path, &target).is_err() {
                continue;
            }
            target
        } else {
            path.clone()
        };
        let target = target.to_string_lossy().to_string();
        if target != b.path {
            let moved = {
                let guard = store().lock().unwrap();
                guard.as_ref().is_some_and(|s| s.move_book(b.id, &target).is_ok())
            };
            // The picker's own copy, not the user's file. Left behind it would
            // be imported a second time the next time something opens it.
            if moved && temp.iter().any(|t| path.starts_with(t)) {
                let _ = std::fs::remove_file(&path);
            }
        }
    }
}

/// Where the library lives, so the settings page can weigh it.
pub(crate) fn db_path() -> &'static OnceLock<PathBuf> {
    static P: OnceLock<PathBuf> = OnceLock::new();
    &P
}

/// The directory Flutter gave us at startup. Rust must not guess where an app
/// may write — it differs on every OS — so everything that needs a place to put
/// a file asks here.
pub(crate) fn data_dir() -> Result<PathBuf, String> {
    db_path()
        .get()
        .and_then(|p| p.parent())
        .map(PathBuf::from)
        .ok_or_else(|| "数据库未初始化".to_string())
}

/// What one book has cost us in AI output, and what deleting it would win back.
#[derive(Debug, Clone)]
pub struct CacheEntry {
    pub book_id: i64,
    pub title: String,
    pub chapter_count: i64,
    /// Chapters that carry a summary — the enrichment pass is resumable, so this
    /// is routinely less than the whole book.
    pub summaries: i64,
    pub summary_bytes: i64,
    pub chunks: i64,
    pub chunk_bytes: i64,
}

#[derive(Debug, Clone)]
pub struct CacheUsage {
    pub books: Vec<CacheEntry>,
    /// The whole library file, which holds the rows above plus the chapter cut,
    /// the reading log and the settings. Always bigger than the sum of the parts.
    pub db_bytes: i64,
}

pub fn cache_usage() -> Result<CacheUsage, String> {
    let books = with_store!(s => s.storage())?
        .into_iter()
        .map(|b| CacheEntry {
            book_id: b.book_id,
            title: b.title,
            chapter_count: b.chapter_count,
            summaries: b.summaries,
            summary_bytes: b.summary_bytes,
            chunks: b.chunks,
            chunk_bytes: b.chunk_bytes,
        })
        .collect();
    let db_bytes = db_path()
        .get()
        .and_then(|p| std::fs::metadata(p).ok())
        .map(|m| m.len() as i64)
        .unwrap_or(0);
    Ok(CacheUsage { books, db_bytes })
}

/// Throw away every summary and mood for a book. The book, its chapters and the
/// reading progress stay: this deletes the model's opinion, not the reader's.
pub fn drop_summaries(book_id: i64) -> Result<(), String> {
    with_store!(s => s.drop_summaries(book_id))?;
    with_store!(s => s.vacuum())
}

/// All of it, in one go, for the "清空这本书的 AI 数据" button: summaries, the
/// index and the drawn 章间立绘, which are drawn again if it is still on.
pub fn drop_book_cache(book_id: i64) -> Result<(), String> {
    crate::api::image::drop_plates(book_id);
    with_store!(s => s.drop_summaries(book_id))?;
    with_store!(s => s.drop_index(book_id))?;
    with_store!(s => s.vacuum())
}

/// The reading log. Unlike summaries and vectors this cannot be recomputed, so
/// the button that calls it says so.
pub fn clear_reading_events() -> Result<(), String> {
    with_store!(s => s.clear_events())?;
    with_store!(s => s.vacuum())
}

#[derive(Debug, Clone)]
pub struct ChapterInfo {
    pub index: u32,
    /// What the author numbered it. Absent, repeated, and out of order in real
    /// books, so never use it as a key — `index` is the key.
    pub number: Option<i64>,
    pub title: String,
    pub start: i64,
    pub end: i64,
    /// One-sentence summary written by the enrichment pass, if it has reached
    /// this chapter. Every UI must render correctly when this is None.
    pub summary: Option<String>,
    /// One-word mood label from the same pass, from a fixed vocabulary. Same
    /// rule: absent until enrichment has been here, and absence must render fine.
    /// No longer written (see `ai::MOOD_LABELS`) and no page shows it; labels
    /// from before are still read back.
    pub mood: Option<String>,
}

#[derive(Debug, Clone)]
pub struct VolumeInfo {
    pub title: String,
    pub first_chapter: u32,
}

#[derive(Debug, Clone)]
pub struct BookInfo {
    pub id: i64,
    pub path: String,
    pub title: String,
    pub author: Option<String>,
    pub encoding: String,
    pub style: String,
    pub total_bytes: i64,
    /// 总字数: every character but whitespace.
    pub char_count: i64,
    pub chapters: Vec<ChapterInfo>,
    pub volumes: Vec<VolumeInfo>,
    pub interstitial_count: u32,
    /// Numbering that does not climb. Shown to the user as a hint, never acted on.
    pub anomalies: Vec<String>,
    pub last_chapter: i64,
    pub last_offset: i64,
    pub cover_path: Option<String>,
    /// Coarse, independent estimates. Never percentages: one scene may advance
    /// several lines, and rules cannot honestly measure exact page share.
    pub career_focus: String,
    pub romance_focus: String,
    pub growth_focus: String,
}

/// What the shelf shows. Deliberately not `BookInfo`: the shelf must not pay for
/// 1500 chapter titles per book.
#[derive(Debug, Clone)]
pub struct ShelfItem {
    pub id: i64,
    pub path: String,
    pub title: String,
    pub author: Option<String>,
    pub chapter_count: i64,
    pub last_chapter: i64,
    pub last_offset: i64,
    pub total_bytes: i64,
    pub last_opened_at: Option<i64>,
    /// When the book first came onto the shelf, in seconds.
    pub added_at: i64,
    /// What the file decoded as, so the user can tell a wrong guess at a glance.
    pub encoding: String,
    /// Stable per title, so a book keeps its cover colour forever.
    pub cover_hue: u32,
    /// The chapter the reader stopped in. Empty for a book never opened.
    pub last_chapter_title: String,
    /// Existing summary for the exact last-read chapter; never starts AI work.
    pub last_chapter_summary: Option<String>,
    /// Pinned books hold the top of the shelf, above recency.
    pub pinned: bool,
    /// 类型标签 (玄幻, 都市…), at most two. Empty when the text does not say, or
    /// when the book has not been decoded yet — it is computed on first open,
    /// and it is a lexicon, not a model: no engine, no download, no waiting.
    pub genre_tags: Vec<String>,
    /// A reader-chosen cover image on disk. None means show the generated cover.
    pub cover_path: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParaKind {
    Body,
    Title,
    /// A volume header. Divides the story; belongs to no chapter.
    Volume,
    /// Author's note or site ad. Rendered, but set apart, and never in the TOC.
    Interstitial,
}

#[derive(Debug, Clone)]
pub struct Paragraph {
    pub kind: ParaKind,
    pub text: String,
    /// Byte offsets into the decoded book. Reading progress, bookmarks and
    /// highlights anchor to these — not to paragraph indices, which move
    /// whenever segmentation improves.
    pub start: i64,
    pub end: i64,
}

/// Decode, structure and register a book. Idempotent: opening a book already on
/// the shelf keeps its id, and therefore its progress and its reading history.
pub fn open_book(path: String) -> Result<BookInfo, String> {
    // The detail page has already decoded most books before the reader opens.
    // Reuse that work when it is still available; if a background task released
    // the cache, fall through to the normal, reliable disk path below.
    if let Some(mut info) = cache()
        .read()
        .unwrap()
        .get(&path)
        .map(|loaded| loaded.info.clone())
    {
        let (mut last_chapter, last_offset) = with_store!(s => s.progress(info.id))?;
        if last_offset > 0 {
            if let Some(actual_chapter) =
                with_store!(s => s.chapter_at_offset(info.id, last_offset))?
            {
                if actual_chapter != last_chapter {
                    with_store!(s => s.repair_progress_chapter(info.id, actual_chapter))?;
                    last_chapter = actual_chapter;
                }
            }
        }
        let summaries: HashMap<i64, String> = with_store!(s => s.chapter_summaries(info.id))?
            .into_iter()
            .collect();
        let moods: HashMap<i64, String> = with_store!(s => s.chapter_moods(info.id))?
            .into_iter()
            .collect();
        for chapter in &mut info.chapters {
            chapter.summary = summaries.get(&(chapter.index as i64)).cloned();
            chapter.mood = moods.get(&(chapter.index as i64)).cloned();
        }
        info.last_chapter = last_chapter;
        info.last_offset = last_offset;
        return Ok(info);
    }

    let d = decode_file(&path)?;
    // Title and author from the head of the file as it is, whatever was cut.
    let m = meta::extract(&path, &d.text);
    let d = cut_text(&path, d)?;
    let fp = fingerprint::fingerprint(d.encoding, &d.text);
    let b = book::build(&d.text, &fp);
    let chapter_records = chapter_records(&d.text, &b.chapters);

    let record = BookRecord {
        id: 0,
        path: path.clone(),
        title: m.title.clone(),
        author: m.author.clone(),
        encoding: d.encoding.to_string(),
        style: format!("{:?}", fp.style),
        total_bytes: d.text.len() as i64,
        chapter_count: b.chapters.len() as i64,
        added_at: store::now(),
        last_opened_at: None,
        last_chapter: 0,
        last_offset: 0,
        pinned_at: None,
        genre_tags: None,
    };

    let (id, moved) = with_store!(s => s.upsert_book_moved(&record, &chapter_records))?;
    crate::api::image::follow_split(id, &moved);

    // Tag the book the first time we ever decode it, and never again: the
    // lexicon reads the whole text, which is fast but not free, and the text
    // does not change. A stored empty string is a real answer — "we looked and
    // it does not say" — and is not retried.
    if with_store!(s => s.genre_tags(id))?.is_none() {
        let tags = genre::tags(&d.text).join("、");
        with_store!(s => s.set_genre_tags(id, &tags))?;
    }
    let (mut last_chapter, last_offset) = with_store!(s => s.progress(id))?;
    if last_offset > 0 {
        if let Some(actual_chapter) = with_store!(s => s.chapter_at_offset(id, last_offset))? {
            if actual_chapter != last_chapter {
                with_store!(s => s.repair_progress_chapter(id, actual_chapter))?;
                last_chapter = actual_chapter;
            }
        }
    }
    let summaries: HashMap<i64, String> = with_store!(s => s.chapter_summaries(id))?
        .into_iter()
        .collect();
    let moods: HashMap<i64, String> = with_store!(s => s.chapter_moods(id))?.into_iter().collect();
    let display_title = with_store!(s => s.custom_title(id))?.unwrap_or(m.title);
    let display_author = with_store!(s => s.custom_author(id))?.or(m.author);
    let cover = with_store!(s => s.cover_path(id))?;

    let shape = (d.text.len() as i64, b.chapters.len() as i64);
    let narrative_labels = with_store!(s => s.narrative_focus(
        id,
        focus::FOCUS_VERSION,
        shape.0,
        shape.1
    ))?;
    let (career_focus, romance_focus, growth_focus) = match narrative_labels {
        Some(labels) => labels,
        None => {
            let narrative = focus::analyze(&d.text, &b.chapters);
            let labels = (
                narrative.career.zh().to_string(),
                narrative.romance.zh().to_string(),
                narrative.growth.zh().to_string(),
            );
            with_store!(s => s.set_narrative_focus(
                id,
                focus::FOCUS_VERSION,
                shape.0,
                shape.1,
                &labels.0,
                &labels.1,
                &labels.2
            ))?;
            labels
        }
    };
    let info = BookInfo {
        id,
        path: path.clone(),
        title: display_title,
        author: display_author,
        encoding: d.encoding.to_string(),
        style: format!("{:?}", fp.style),
        total_bytes: d.text.len() as i64,
        char_count: d.text.chars().filter(|c| !c.is_whitespace()).count() as i64,
        chapters: b
            .chapters
            .iter()
            .map(|c| ChapterInfo {
                index: c.index as u32,
                number: c.number.map(|n| n as i64),
                title: c.title.clone(),
                start: c.span.start as i64,
                end: c.span.end as i64,
                summary: summaries.get(&(c.index as i64)).cloned(),
                mood: moods.get(&(c.index as i64)).cloned(),
            })
            .collect(),
        volumes: b
            .volumes
            .iter()
            .map(|v| VolumeInfo {
                title: v.title.clone(),
                first_chapter: v.first_chapter as u32,
            })
            .collect(),
        interstitial_count: b.interstitials.len() as u32,
        anomalies: b.anomalies.clone(),
        last_chapter,
        last_offset,
        cover_path: cover,
        career_focus,
        romance_focus,
        growth_focus,
    };

    cache().write().unwrap().insert(
        path,
        Loaded {
            info: info.clone(),
            volume_starts: b.volumes.iter().map(|v| v.span.start).collect(),
            text: d.text,
            style: fp.style,
            hard_wrap: fp.hard_wrap_width,
            chapters: b.chapters,
        },
    );
    Ok(info)
}

/// The book's file decoded the way the reader chose, or detected.
pub(crate) fn decode_file(path: &str) -> Result<decode::Decoded, String> {
    let raw = std::fs::read(path).map_err(|e| format!("读取失败: {e}"))?;
    match with_store!(s => s.encoding_override(path))? {
        Some(label) => decode::decode_as(&raw, &label).ok_or_else(|| format!("未知编码: {label}")),
        None => Ok(decode::decode(&raw)),
    }
}

/// What 文本整理 took out of the book, when it was taken out of this text: cuts
/// made on a file that has since changed are not laid over the new one.
pub(crate) fn cuts_for(path: &str, original: &str) -> Result<cleanup::Cuts, String> {
    let Some((base, ranges)) = with_store!(s => s.text_cuts(path))? else {
        return Ok(cleanup::Cuts::default());
    };
    let cuts = cleanup::Cuts::new(ranges.into_iter().map(|(a, b)| a as usize..b as usize).collect());
    Ok(if base == original.len() as i64 && cuts.fits(original) {
        cuts
    } else {
        cleanup::Cuts::default()
    })
}

/// The decoded file with what 文本整理 took out of it gone: the text every part
/// of the app reads.
fn cut_text(path: &str, d: decode::Decoded) -> Result<decode::Decoded, String> {
    let cuts = cuts_for(path, &d.text)?;
    Ok(if cuts.is_empty() {
        d
    } else {
        decode::Decoded {
            text: cuts.apply(&d.text),
            ..d
        }
    })
}

/// Whether 文本整理 has taken anything out of the book.
pub(crate) fn is_cut(path: &str) -> Result<bool, String> {
    Ok(with_store!(s => s.text_cuts(path))?.is_some())
}

fn chapter_records(text: &str, chapters: &[book::Chapter]) -> Vec<ChapterRecord> {
    chapters
        .iter()
        .map(|c| ChapterRecord {
            index: c.index as i64,
            number: c.number.map(|n| n as i64),
            title: c.title.clone(),
            start: c.span.start as i64,
            end: c.span.end as i64,
            body_start: c.body_start as i64,
            text_hash: store::text_hash(&text[c.body_start..c.span.end]),
        })
        .collect()
}

/// Lay other cuts over the book's file — `next` decides them from the file and
/// the cuts it has now — and move everything stored about the book onto the
/// text they leave. The book is closed after, so the next read opens the new
/// text.
pub(crate) fn recut_book(
    path: &str,
    book_id: i64,
    next: impl FnOnce(&str, &cleanup::Cuts) -> Result<cleanup::Cuts, String>,
) -> Result<(), String> {
    let d = decode_file(path)?;
    let old = cuts_for(path, &d.text)?;
    let new = next(&d.text, &old)?;
    if !new.fits(&d.text) {
        return Err("要删除的位置不对，请重新查找".into());
    }
    let text = new.apply(&d.text);
    let fp = fingerprint::fingerprint(d.encoding, &text);
    let b = book::build(&text, &fp);
    let records = chapter_records(&text, &b.chapters);
    let cuts: Vec<(i64, i64)> = new
        .ranges()
        .iter()
        .map(|r| (r.start as i64, r.end as i64))
        .collect();
    let base = (!new.is_empty()).then_some(d.text.len() as i64);
    let moved = |y: i64| new.forward(old.back(y.max(0) as usize)) as i64;
    let moved = with_store!(s => s.recut(book_id, text.len() as i64, &records, &moved, base, &cuts))?;
    crate::api::image::follow_split(book_id, &moved);
    close_book(path.to_string());
    Ok(())
}

/// Re-parse a book with a user-chosen encoding (`None` returns to detection).
/// The choice persists, so the book decodes correctly on every future open.
pub fn set_book_encoding(
    book_id: i64,
    path: String,
    encoding: Option<String>,
) -> Result<BookInfo, String> {
    with_store!(s => s.set_encoding_override(book_id, encoding.as_deref()))?;
    // Cuts were made on the text as it decoded before.
    with_store!(s => s.clear_cuts(book_id))?;
    close_book(path.clone());
    // The old tags were computed from the old decoding — which, if the user is
    // here, was mojibake. Clear them so the re-open re-tags from the real text.
    with_store!(s => s.clear_genre_tags(book_id))?;
    open_book(path)
}

pub fn chapter_paragraphs(path: String, index: u32) -> Result<Vec<Paragraph>, String> {
    let guard = cache().read().unwrap();
    let l = guard.get(&path).ok_or("书未打开")?;
    let c = l.chapters.get(index as usize).ok_or("章节不存在")?;

    let mut out: Vec<Paragraph> = Vec::new();
    let mut off = c.span.start;
    // Was the previous physical line cut by a fixed wrap width? Then this line
    // is its continuation, not a new paragraph.
    let mut carry = false;
    for line in l.text[c.span.start..c.span.end].split('\n') {
        let (start, end) = (off, off + line.len());
        off = end + 1;
        if line.trim().is_empty() {
            carry = false; // a blank line ends a paragraph whatever the widths say
            continue;
        }
        let is_title = start == c.span.start && c.body_start > c.span.start;
        let kind = if l.volume_starts.contains(&start) {
            ParaKind::Volume
        } else {
            match book::line_kind(line, is_title, l.style) {
                LineKind::ChapterTitle => ParaKind::Title,
                LineKind::Interstitial => ParaKind::Interstitial,
                LineKind::Body => ParaKind::Body,
            }
        };
        // Strip the indent for display: it is a structural marker, and the
        // renderer applies its own first-line indent from user settings.
        let text = line.trim().to_string();

        match out.last_mut() {
            Some(last) if carry && kind == ParaKind::Body && last.kind == ParaKind::Body => {
                repair::join(&mut last.text, &text);
                last.end = end as i64;
            }
            _ => out.push(Paragraph {
                kind,
                text,
                start: start as i64,
                end: end as i64,
            }),
        }
        carry = kind == ParaKind::Body && l.hard_wrap.is_some_and(|w| repair::continues(line, w));
    }
    Ok(out)
}

/// Tag every book that has never been tagged, and say how many were.
///
/// Books already on the shelf when this feature landed have no tags, and a book
/// is only tagged when it is decoded — which for an unopened book is never. So
/// the shelf asks for a backfill once on startup. It reads and decodes each
/// untagged file, which is why it runs on the Rust worker pool and not on the
/// way to painting a frame.
pub fn backfill_genres() -> Result<u32, String> {
    let todo: Vec<(i64, String)> = {
        let s = store().lock().unwrap();
        let s = s.as_ref().ok_or("数据库未初始化")?;
        s.library()
            .map_err(|e| format!("{e}"))?
            .into_iter()
            .filter(|b| b.genre_tags.is_none())
            .map(|b| (b.id, b.path))
            .collect()
    };

    let mut done = 0;
    for (id, path) in todo {
        // A file that has moved or gone is not an error here — it will report
        // itself the moment the reader taps it. Skip and carry on.
        let Ok(d) = decode_file(&path) else {
            continue;
        };
        let tags = genre::tags(&d.text).join("、");
        with_store!(s => s.set_genre_tags(id, &tags))?;
        done += 1;
    }
    Ok(done)
}

pub fn list_books() -> Result<Vec<ShelfItem>, String> {
    let mut guard = store().lock().unwrap();
    let s = guard.as_mut().ok_or("数据库未初始化")?;
    let books = s.library().map_err(|e| format!("{e}"))?;
    Ok(books
        .into_iter()
        .map(|b| ShelfItem {
            cover_hue: meta::cover_hue(&b.title) as u32,
            last_chapter_summary: if b.last_opened_at.is_some() {
                s.chapter_summary(b.id, b.last_chapter).ok().flatten()
            } else {
                None
            },
            last_chapter_title: s
                .chapter_title(b.id, b.last_chapter)
                .ok()
                .flatten()
                .unwrap_or_default(),
            id: b.id,
            path: b.path,
            title: b.title,
            author: b.author,
            encoding: b.encoding,
            chapter_count: b.chapter_count,
            last_chapter: b.last_chapter,
            last_offset: b.last_offset,
            total_bytes: b.total_bytes,
            last_opened_at: b.last_opened_at,
            added_at: b.added_at,
            pinned: b.pinned_at.is_some(),
            genre_tags: b
                .genre_tags
                .unwrap_or_default()
                .split('、')
                .filter(|t| !t.is_empty())
                .map(str::to_string)
                .collect(),
            cover_path: s.cover_path(b.id).ok().flatten(),
        })
        .collect())
}

pub fn save_progress(book_id: i64, chapter: i64, offset: i64) -> Result<(), String> {
    let actual_chapter = with_store!(s => s.chapter_at_offset(book_id, offset))?.unwrap_or(chapter);
    with_store!(s => s.save_progress(book_id, actual_chapter, offset))
}

#[derive(Debug, Clone)]
pub struct BookAnnotation {
    pub id: i64,
    pub book_id: i64,
    pub chapter: i64,
    pub start: i64,
    pub end: i64,
    pub quote: String,
    pub body: String,
    pub visibility: String,
    pub sync_id: Option<String>,
    pub created_at: i64,
    pub updated_at: i64,
}

pub fn list_annotations(book_id: i64) -> Result<Vec<BookAnnotation>, String> {
    let rows = with_store!(s => s.annotations(book_id))?;
    Ok(rows
        .into_iter()
        .map(|a| BookAnnotation {
            id: a.id,
            book_id: a.book_id,
            chapter: a.chapter,
            start: a.start,
            end: a.end,
            quote: a.quote,
            body: a.body,
            visibility: a.visibility,
            sync_id: a.sync_id,
            created_at: a.created_at,
            updated_at: a.updated_at,
        })
        .collect())
}

pub fn save_annotation(
    annotation_id: Option<i64>,
    book_id: i64,
    chapter: i64,
    start: i64,
    end: i64,
    quote: String,
    body: String,
) -> Result<i64, String> {
    let body = body.trim();
    if body.is_empty() {
        return Err("标注内容不能为空".to_string());
    }
    if end < start {
        return Err("标注位置无效".to_string());
    }
    with_store!(s => s.save_annotation(
        annotation_id,
        book_id,
        chapter,
        start,
        end,
        quote.trim(),
        body
    ))
}

pub fn delete_annotation(book_id: i64, annotation_id: i64) -> Result<(), String> {
    with_store!(s => s.delete_annotation(book_id, annotation_id))
}

pub fn list_completed_chapters(book_id: i64) -> Result<Vec<i64>, String> {
    with_store!(s => s.completed_chapters(book_id))
}

pub fn mark_chapter_completed(book_id: i64, chapter: i64) -> Result<(), String> {
    with_store!(s => s.mark_chapter_completed(book_id, chapter))
}

/// One reading session. Never fabricated: a session with no movement is not
/// written, so the heatmap counts reading, not idling with the app open.
pub fn log_event(book_id: i64, started: i64, ended: i64, from: i64, to: i64) -> Result<(), String> {
    with_store!(s => s.log_event(book_id, started, ended, from, to))
}

#[derive(Debug, Clone)]
pub struct ReadingEvent {
    pub book_id: i64,
    pub started: i64,
    pub ended: i64,
}

/// Sessions since a cutoff, oldest first. The UI buckets them into local days;
/// unix timestamps know no timezone.
pub fn list_events(since: i64) -> Result<Vec<ReadingEvent>, String> {
    let rows = with_store!(s => s.events_since(since))?;
    Ok(rows
        .into_iter()
        .map(|(book_id, started, ended)| ReadingEvent {
            book_id,
            started,
            ended,
        })
        .collect())
}

#[derive(Debug, Clone)]
pub struct BookTime {
    pub title: String,
    pub seconds: i64,
}

/// Total reading time per book, most-read first.
pub fn time_per_book() -> Result<Vec<BookTime>, String> {
    let rows = with_store!(s => s.time_per_book())?;
    Ok(rows
        .into_iter()
        .map(|(title, seconds)| BookTime { title, seconds })
        .collect())
}

pub fn remove_book(book_id: i64) -> Result<(), String> {
    if let Some(cover) = with_store!(s => s.cover_path(book_id))? {
        let _ = std::fs::remove_file(&cover);
    }
    crate::api::image::drop_plates(book_id);
    with_store!(s => s.remove_book(book_id))
}

/// Delete a book and everything the app ever made of it: chapters, summaries,
/// moods, the semantic index, the reading log, the progress. The `books` row is
/// the root of all of it and the schema cascades, so one DELETE takes the lot.
///
/// The file goes too — but only if it is a file we made. A book downloaded from
/// a source lives in our own books directory and is ours to remove; a TXT the
/// reader imported from their own disk is theirs, sits wherever they keep it,
/// and is not ours to delete no matter what button they pressed in here.
pub fn delete_book(book_id: i64) -> Result<(), String> {
    let path = with_store!(s => s.book_path(book_id))?;
    if let Some(cover) = with_store!(s => s.cover_path(book_id))? {
        let _ = std::fs::remove_file(&cover);
    }
    crate::api::image::drop_plates(book_id);
    with_store!(s => s.remove_book(book_id))?;
    if let Some(path) = path {
        let ours = data_dir()?.join("books");
        let path = PathBuf::from(path);
        if path.starts_with(&ours) {
            let _ = std::fs::remove_file(&path);
        }
    }
    Ok(())
}

/// Change how a book is titled everywhere in the app. The TXT file itself is
/// never touched. An empty (or blank) name clears the override and the title
/// parsed from the file comes back.
pub fn rename_book(book_id: i64, title: String) -> Result<(), String> {
    let t = title.trim();
    with_store!(s => s.rename_book(book_id, (!t.is_empty()).then_some(t)))
}

/// Change a book's author everywhere in the app. Like [`rename_book`], the TXT is
/// never touched, and a blank value clears the override so the parsed author
/// returns.
pub fn set_book_author(book_id: i64, author: String) -> Result<(), String> {
    let a = author.trim();
    with_store!(s => s.set_author(book_id, (!a.is_empty()).then_some(a)))
}

/// Adopt a chosen image as this book's cover. We copy it into our own data dir
/// rather than referencing it in place, so the cover survives the original being
/// moved or deleted — the same principle as never depending on the TXT's path
/// for anything but reading it.
pub fn set_book_cover(book_id: i64, src: String) -> Result<(), String> {
    let dir = data_dir()?.join("covers");
    std::fs::create_dir_all(&dir).map_err(|e| format!("创建封面目录失败: {e}"))?;
    let ext = std::path::Path::new(&src)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("img")
        .to_lowercase();
    let dest = dir.join(format!("{book_id}.{ext}"));
    let dest_str = dest.to_string_lossy().to_string();
    // A previous cover in a different format would otherwise be orphaned.
    if let Some(old) = with_store!(s => s.cover_path(book_id))? {
        if old != dest_str {
            let _ = std::fs::remove_file(&old);
        }
    }
    std::fs::copy(&src, &dest).map_err(|e| format!("复制封面失败: {e}"))?;
    with_store!(s => s.set_cover(book_id, Some(&dest_str)))
}

/// Drop the custom cover and fall back to the generated one, deleting our copy.
pub fn clear_book_cover(book_id: i64) -> Result<(), String> {
    if let Some(old) = with_store!(s => s.cover_path(book_id))? {
        let _ = std::fs::remove_file(&old);
    }
    with_store!(s => s.set_cover(book_id, None))
}

/// Pin a book to the top of the shelf, or release it back into recency order.
pub fn set_book_pinned(book_id: i64, pinned: bool) -> Result<(), String> {
    with_store!(s => s.set_pinned(book_id, pinned))
}

/// Persist a drag-and-drop ordering of the pinned zone; first id ends on top.
/// Books not in `ids` that were pinned stay pinned — pass the complete zone.
pub fn set_pin_order(ids: Vec<i64>) -> Result<(), String> {
    with_store!(s => s.set_pin_order(&ids))
}

pub fn close_book(path: String) {
    cache().write().unwrap().remove(&path);
}

pub(crate) fn is_loaded(path: &str) -> bool {
    cache().read().unwrap().contains_key(path)
}

/// Decode and cut the book if this run has not already. Everything that reaches
/// into a book's text — titles, chunks, snippets — needs it in the cache first,
/// and features reachable from the shelf run against books nobody has opened.
/// Cheap when it is already there, which is the common case.
pub(crate) fn ensure_loaded(path: &str) -> Result<(), String> {
    if !is_loaded(path) {
        open_book(path.to_string())?;
    }
    Ok(())
}

/// One place in the book, found by either search. `score` is 1.0 for a literal
/// match — it either says the words or it does not — and the cosine for a
/// semantic one.
#[derive(Debug, Clone)]
pub struct SearchHit {
    pub chapter: u32,
    pub title: String,
    /// Byte offset in the decoded text: where the reader is sent.
    pub start: i64,
    pub text: String,
    pub score: f32,
}

/// Literal search: the words, exactly as typed, through `up_to_chapter`. No
/// model, no index, nothing to install — it works on a book imported thirty
/// seconds ago.
pub fn search_text(
    path: String,
    query: String,
    up_to_chapter: i64,
    k: u32,
) -> Result<Vec<SearchHit>, String> {
    let q = query.trim();
    if q.is_empty() {
        return Ok(Vec::new());
    }
    let guard = cache().read().unwrap();
    let l = guard.get(&path).ok_or("书未打开")?;

    let last = (up_to_chapter.max(0) as usize).min(l.chapters.len().saturating_sub(1));
    let end = l.chapters.get(last).map(|c| c.span.end).unwrap_or(0);

    let mut out = Vec::new();
    for (pos, _) in l.text[..end].match_indices(q) {
        // Which chapter holds this byte? The spans are sorted and contiguous.
        let ch = l
            .chapters
            .partition_point(|c| c.span.start <= pos)
            .saturating_sub(1);
        out.push(SearchHit {
            chapter: ch as u32,
            title: l
                .chapters
                .get(ch)
                .map(|c| c.title.clone())
                .unwrap_or_default(),
            start: pos as i64,
            text: around(&l.text, pos, q.len(), 20, 60),
            score: 1.0,
        });
        if out.len() == k as usize {
            break;
        }
    }
    Ok(out)
}

/// The match with enough of its sentence around it to be recognizable.
fn around(text: &str, pos: usize, len: usize, before: usize, after: usize) -> String {
    let mut s = pos;
    for _ in 0..before {
        match text[..s].char_indices().next_back() {
            Some((i, c)) if c != '\n' => s = i,
            _ => break,
        }
    }
    let mut e = (pos + len).min(text.len());
    while e < text.len() && !text.is_char_boundary(e) {
        e += 1;
    }
    for _ in 0..after {
        match text[e..].chars().next() {
            Some(c) if c != '\n' => e += c.len_utf8(),
            _ => break,
        }
    }
    text[s..e].trim().to_string()
}

/// One chapter cut into retrieval chunks, each carrying the byte span it covers.
pub(crate) fn chapter_chunks(path: &str, index: u32) -> Result<Vec<chunk::Chunk>, String> {
    let guard = cache().read().unwrap();
    let l = guard.get(path).ok_or("书未打开")?;
    let c = l.chapters.get(index as usize).ok_or("章节不存在")?;
    Ok(chunk::chunk_body(
        &l.text,
        c.body_start,
        c.span.end,
        chunk::TARGET_CHARS,
    ))
}

pub(crate) fn chapter_titles(path: &str) -> Result<Vec<String>, String> {
    let guard = cache().read().unwrap();
    let l = guard.get(path).ok_or("书未打开")?;
    Ok(l.chapters.iter().map(|c| c.title.clone()).collect())
}

/// The book's text, lent to `f`: what search reads its chunks' words from.
pub(crate) fn with_text<R>(path: &str, f: impl FnOnce(&str) -> R) -> Result<R, String> {
    let guard = cache().read().unwrap();
    let l = guard.get(path).ok_or("书未打开")?;
    Ok(f(&l.text))
}

/// The text behind a byte span, for showing a search hit in its own words.
/// Clamped to char boundaries: the span came from an index that may have been
/// built against a different decoding of the same file.
pub(crate) fn snippet(
    path: &str,
    start: i64,
    end: i64,
    max_chars: usize,
) -> Result<String, String> {
    let guard = cache().read().unwrap();
    let l = guard.get(path).ok_or("书未打开")?;
    let (mut s, mut e) = (start.max(0) as usize, (end as usize).min(l.text.len()));
    if s >= e {
        return Ok(String::new());
    }
    while s < e && !l.text.is_char_boundary(s) {
        s += 1;
    }
    while e > s && !l.text.is_char_boundary(e) {
        e -= 1;
    }
    let body: String = l.text[s..e]
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    Ok(match body.char_indices().nth(max_chars) {
        Some((i, _)) => format!("{}…", &body[..i]),
        None => body,
    })
}

/// 节奏图: one intensity score per chapter, in table-of-contents order — 0 is
/// this book's median, higher is more intense. `None` for a chapter too short
/// to say (an author's note). Counted from the whole text by
/// `novel_core::pace`, no model, a few dozen milliseconds for a long book, so it
/// is ready the moment the book is and is never stored.
pub fn chapter_pace(path: String) -> Result<Vec<Option<f64>>, String> {
    ensure_loaded(&path)?;
    let guard = cache().read().unwrap();
    let l = guard.get(&path).ok_or("书未打开")?;
    Ok(pace::scores(&l.text, &l.chapters))
}

/// Per-chapter pacing score + 1-2 concise driver tags (冲突/危机/悬疑/情绪/快节奏/日常/铺垫/推进).
#[derive(Debug, Clone)]
pub struct ChapterPaceInfo {
    pub score: Option<f64>,
    pub tags: Vec<String>,
}

/// 节奏图详情: per-chapter score and concise tags for UI hints around the
/// reader's current chapter.
pub fn chapter_pace_detail(path: String) -> Result<Vec<ChapterPaceInfo>, String> {
    ensure_loaded(&path)?;
    let guard = cache().read().unwrap();
    let l = guard.get(&path).ok_or("书未打开")?;
    Ok(pace::analyze(&l.text, &l.chapters)
        .into_iter()
        .map(|c| ChapterPaceInfo {
            score: c.score,
            tags: c.tags.into_iter().map(|s| s.to_string()).collect(),
        })
        .collect())
}

/// One recurring phrase / writing tic discovered in a book.
pub struct TicItem {
    pub phrase: String,
    pub category: String,
    pub count: u32,
    pub per_10k: f64,
    pub chapter_hits: u32,
    pub peak_chapter: u32,
    pub peak_count: u32,
    pub sample: String,
    pub sample_chapter: u32,
    pub buckets: Vec<u32>,
}

/// 作者口癖: writing habits, stylistic fingerprint, and signature phrases.
pub struct AuthorTics {
    pub total_chars: u32,
    pub chapter_count: u32,
    pub dialogue_ratio: f64,
    pub avg_sentence_len: f64,
    pub exclam_per_10k: f64,
    pub ellipsis_per_10k: f64,
    pub question_per_10k: f64,
    pub style_tags: Vec<String>,
    pub items: Vec<TicItem>,
}

/// 作者口癖: analyze author tics & writing style across the whole book without a model.
pub fn author_tics(path: String) -> Result<AuthorTics, String> {
    ensure_loaded(&path)?;
    let guard = cache().read().unwrap();
    let l = guard.get(&path).ok_or("书未打开")?;
    let r = novel_core::tics::analyze(&l.text, &l.chapters);
    Ok(AuthorTics {
        total_chars: r.total_chars as u32,
        chapter_count: r.chapter_count as u32,
        dialogue_ratio: r.dialogue_ratio,
        avg_sentence_len: r.avg_sentence_len,
        exclam_per_10k: r.exclam_per_10k,
        ellipsis_per_10k: r.ellipsis_per_10k,
        question_per_10k: r.question_per_10k,
        style_tags: r.style_tags,
        items: r
            .items
            .into_iter()
            .map(|it| TicItem {
                phrase: it.phrase,
                category: it.category,
                count: it.count as u32,
                per_10k: it.per_10k,
                chapter_hits: it.chapter_hits as u32,
                peak_chapter: it.peak_chapter as u32,
                peak_count: it.peak_count as u32,
                sample: it.sample,
                sample_chapter: it.sample_chapter as u32,
                buckets: it.buckets,
            })
            .collect(),
    })
}

/// The same scores for a book that may not be open, without opening it: the
/// statistics page asks about several books, and putting each one into the
/// cache would hold their whole text in memory for nothing — while closing one
/// afterwards could pull it out from under the reader.
pub(crate) fn pace_scores_quietly(path: &str) -> Result<Vec<Option<f64>>, String> {
    read_quietly(path, |text, chapters| pace::scores(text, chapters))
}

/// Run `f` over a book's text and chapters, from the reader's cache when the
/// book is open and from the file when it is not, without opening it: see
/// [`pace_scores_quietly`].
pub(crate) fn read_quietly<T>(
    path: &str,
    f: impl FnOnce(&str, &[book::Chapter]) -> T,
) -> Result<T, String> {
    if let Some(l) = cache().read().unwrap().get(path) {
        return Ok(f(&l.text, &l.chapters));
    }
    let d = cut_text(path, decode_file(path)?)?;
    let fp = fingerprint::fingerprint(d.encoding, &d.text);
    let b = book::build(&d.text, &fp);
    Ok(f(&d.text, &b.chapters))
}

/// What the chapter pass reads: the chapter's opening and its close, and
/// between them, from each quarter of the middle, the paragraphs that carry the
/// plot. The same 1800 characters the old head-and-tail cut read, but the
/// middle no longer goes unseen. Measured on 30 chapters of one book against
/// the original text, same model: better on 16, worse on 3; reading the whole
/// chapter was no better still, so the rest is the model's own reach.
///
/// Not the title: handed 「第81章 ……」 the model copied it into 29 of 502
/// summaries, and the backgrounds read from them went chapter by chapter. Nor a
/// title left after the chapter's last words ([without_closing_title]).
pub(crate) fn summary_excerpt(path: &str, index: u32) -> Result<String, String> {
    let guard = cache().read().unwrap();
    let l = guard.get(path).ok_or("书未打开")?;
    let c = l.chapters.get(index as usize).ok_or("章节不存在")?;
    Ok(digest(&l.text[c.body_start..c.span.end]))
}

const DIGEST_BUDGET: usize = 1800;
const DIGEST_HEAD: usize = 450;
const DIGEST_TAIL: usize = 350;
const DIGEST_ZONES: usize = 4;

/// Words that tend to sit where something happens.
const PLOT_CUES: [&str; 31] = [
    "发现", "原来", "竟然", "居然", "突然", "终于", "决定", "真相", "凶手", "计划", "死", "杀",
    "逃", "救", "抓", "失踪", "承认", "答应", "拒绝", "告诉", "明白", "意识到", "怀疑", "确认",
    "消失", "出现", "离开", "回溯", "报警", "警察", "受伤",
];

/// How far from the end a title still means what follows it is not the chapter.
const CLOSING_TITLE_REACH: usize = 3;

/// The chapter up to a title among its last lines, and what follows that title:
/// 陈二狗's 第4卷 那一束狗尾巴草 closing a chapter became its whole summary, and
/// 九州's next volume comes with its 内容简介 under it. A chapter that is nothing
/// but such lines stays as it is.
fn without_closing_title(body: &str) -> &str {
    let (mut end, mut cursor, mut past) = (body.len(), body.len(), 0);
    while past < CLOSING_TITLE_REACH && cursor > 0 {
        let start = body[..cursor].trim_end().rfind('\n').map_or(0, |i| i + 1);
        if chapters::is_title_line(&body[start..cursor]) {
            end = start;
            past = 0;
        } else {
            past += 1;
        }
        cursor = start;
    }
    if body[..end].trim().is_empty() {
        body
    } else {
        &body[..end]
    }
}

pub(crate) fn digest(body: &str) -> String {
    let body = without_closing_title(body).trim();
    let paras: Vec<&str> = body
        .split('\n')
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .collect();
    let n = |p: &str| p.chars().count();
    if n(body) <= DIGEST_BUDGET || paras.len() < 3 {
        return if n(body) <= DIGEST_BUDGET {
            body.to_string()
        } else {
            excerpt(body, 1400, 400)
        };
    }

    // The opening, the last paragraph cut at a sentence end.
    let mut head: Vec<String> = vec![];
    let mut used = 0;
    let mut i = 0;
    while i < paras.len() && used < DIGEST_HEAD {
        let p = if used + n(paras[i]) > DIGEST_HEAD + 80 {
            clip(paras[i], DIGEST_HEAD - used)
        } else {
            paras[i].to_string()
        };
        used += n(&p);
        head.push(p);
        i += 1;
    }
    // The close, whole paragraphs from the end.
    let mut j = paras.len();
    let mut tail_used = 0;
    while j > i && tail_used < DIGEST_TAIL {
        if tail_used + n(paras[j - 1]) > DIGEST_TAIL + 80 && tail_used > 0 {
            break;
        }
        j -= 1;
        tail_used += n(paras[j]);
    }
    // In each quarter of the middle, the paragraphs that score best, in turn,
    // while its share of the budget lasts.
    let middle: Vec<usize> = (i..j).collect();
    let share = DIGEST_BUDGET.saturating_sub(used + tail_used) / DIGEST_ZONES;
    let mut picked: Vec<(usize, String)> = vec![];
    if !middle.is_empty() {
        let zone = middle.len().div_ceil(DIGEST_ZONES);
        for quarter in middle.chunks(zone) {
            let mut order = quarter.to_vec();
            order.sort_by(|&a, &b| plot_score(paras[b]).total_cmp(&plot_score(paras[a])));
            let mut left = share;
            for k in order {
                if left < 30 {
                    break;
                }
                let p = clip(paras[k], left);
                if n(&p) < 10 {
                    continue;
                }
                left -= n(&p);
                picked.push((k, p));
            }
        }
    }
    picked.sort();

    // In the book's order; a gap is marked, so no line reads as following on
    // from one it did not follow.
    let mut out = vec![head.join("\n")];
    let mut last = i - 1;
    for (k, p) in picked {
        out.push(if k == last + 1 { p } else { format!("……\n{p}") });
        last = k;
    }
    let tail = paras[j..].join("\n");
    out.push(if j == last + 1 { tail } else { format!("……\n{tail}") });
    out.join("\n")
}

/// Narration over dialogue, plot words over scenery, per length so a long
/// paragraph does not win by size alone.
fn plot_score(p: &str) -> f64 {
    let len = p.chars().count();
    let mut s = 2.0 * PLOT_CUES.iter().map(|k| p.matches(k).count()).sum::<usize>() as f64;
    if !p.starts_with(['“', '"', '「']) {
        s += 1.5;
    }
    if len < 10 {
        s -= 2.0;
    }
    s / (len as f64).powf(0.3)
}

/// At most `max` characters, ending on a sentence end when one comes late
/// enough.
fn clip(p: &str, max: usize) -> String {
    let chars: Vec<char> = p.chars().collect();
    if chars.len() <= max {
        return p.to_string();
    }
    let cut = chars[..max]
        .iter()
        .rposition(|c| "。！？…”".contains(*c));
    match cut {
        Some(c) if c > max / 3 => chars[..=c].iter().collect(),
        _ => chars[..max].iter().collect(),
    }
}

/// The opening and the close, the middle left out.
pub(crate) fn excerpt(body: &str, head_chars: usize, tail_chars: usize) -> String {
    let body = body.trim();
    let n = body.chars().count();
    if n <= head_chars + tail_chars {
        return body.to_string();
    }
    let head_end = body
        .char_indices()
        .nth(head_chars)
        .map(|(i, _)| i)
        .unwrap_or(body.len());
    let tail_start = body
        .char_indices()
        .rev()
        .nth(tail_chars - 1)
        .map(|(i, _)| i)
        .unwrap_or(0);
    format!("{}\n……\n{}", &body[..head_end], &body[tail_start..])
}

// ── 人物图谱 ─────────────────────────────────────────────────────────────────
//
// Who is in the book and who stands with whom — the whole thing built by
// counting (novel_core::cast), not by asking a model to read. The one place a
// model earns its keep is turning an edge with no decisive appellation into one
// relationship label from a closed set, and that lives in `ai.rs`; here the
// graph comes out with the labels the rules could settle on their own, and the
// rest marked None for the model to fill (or to stay 不明).
//
// Capped at the reader's progress, like everything else that reaches into a
// book except 排雷: the graph of the first fifty chapters must not draw an edge
// that only exists because of chapter six hundred.

#[derive(Debug, Clone)]
pub struct CastPerson {
    pub name: String,
    /// Shorter forms folded in (吕小鱼 ← 小鱼).
    pub aliases: Vec<String>,
    pub mentions: u32,
    /// Distinct chapters the person appears in, within the scanned range.
    pub chapters: u32,
    pub first_chapter: u32,
    /// The statistics could not tell whether this is a person; the model has not
    /// ruled on it yet. Shown dimmed, and it is what 校对人物 asks about.
    pub uncertain: bool,
    /// The model's prose account of who this character is, or None until it has
    /// written one. Every UI must render correctly when this is None.
    pub background: Option<String>,
    /// What [`Self::background`] was written from, said for the reader
    /// (原文摘句), or None when unknown.
    pub background_source: Option<String>,
    /// The background predates recorded sources and came from the older
    /// sentence sample. The old one is still shown until the reader asks for a
    /// new one.
    pub background_outdated: bool,
    /// The sentences that account rests on — shown to the reader, so a claim
    /// about a character can always be traced back to the book.
    pub evidence: Vec<RelEvidence>,
    /// Mention counts per equal-chapter bucket across the scanned range.
    pub timeline: Vec<u32>,
}

#[derive(Debug, Clone)]
pub struct RelEvidence {
    pub chapter: u32,
    pub text: String,
}

#[derive(Debug, Clone)]
pub struct CastRelation {
    /// Indices into [`CastGraph::people`].
    pub a: u32,
    pub b: u32,
    /// Sharing a sentence counts double sharing a paragraph.
    pub weight: u32,
    /// The model's prose summary of how the pair get on, or None until it has
    /// written one. (Field kept named `label` to avoid a bridge regeneration; it
    /// carries a sentence now, not a category.)
    pub label: Option<String>,
    /// Pre-formatted appellation chips ("同学×5"), for the evidence panel.
    pub hints: Vec<String>,
    pub evidence: Vec<RelEvidence>,
}

#[derive(Debug, Clone)]
pub struct CastGraph {
    pub people: Vec<CastPerson>,
    pub edges: Vec<CastRelation>,
    /// Chapters actually scanned — the spoiler cap — so the UI can say "up to
    /// chapter N" instead of implying it read the whole book.
    pub upto: u32,
    /// The lead the graph is built around, by index into `people`: never
    /// one the reader can remove.
    pub center: u32,
}

#[derive(Debug, Clone)]
pub struct RelationshipEvidenceInfo {
    pub chapter: u32,
    pub person: String,
    pub kind: String,
    pub text: String,
}

#[derive(Debug, Clone)]
pub struct RelationshipPersonInfo {
    pub name: String,
    pub status: String,
    pub evidence: Vec<RelationshipEvidenceInfo>,
}

#[derive(Debug, Clone)]
pub struct RelationshipStructureInfo {
    pub label: String,
    pub reason: String,
    pub confidence: u32,
    pub protagonist: String,
    pub analyzed_chapters: u32,
    pub candidate_count: u32,
    pub people: Vec<RelationshipPersonInfo>,
    pub group_evidence: Vec<RelationshipEvidenceInfo>,
}

/// Number of chapters to scan for a reader sitting in `up_to_chapter`: that
/// chapter and everything before it, never past. A book never opened sits at 0,
/// so it scans its first chapter and no more.
fn scan_span(l: &Loaded, up_to_chapter: i64) -> usize {
    ((up_to_chapter.max(0) as usize) + 1).min(l.chapters.len())
}

/// Scan once, then never again: the built graph is stored against the book and
/// the chapter count it was built from. 剑来 is 41 MB and 1275 chapters, and the
/// reader should wait for that exactly one time.
pub(crate) fn scan_cached(
    path: &str,
    book_id: i64,
    up_to_chapter: i64,
) -> Result<(novel_core::cast::Cast, usize), String> {
    let (upto, total) = {
        let guard = cache().read().unwrap();
        let l = guard.get(path).ok_or("书未打开")?;
        (scan_span(l, up_to_chapter), l.chapters.len() as i64)
    };
    let hit = with_store!(s => s.cast_cache(book_id, upto as i64, total))
        .ok()
        .flatten();
    if let Some(json) = hit {
        // A graph built by an older scan (fewer people, thinner evidence) is
        // wrong to reuse — the version guards against a new binary serving it.
        if let Ok(cast) = serde_json::from_str::<novel_core::cast::Cast>(&json) {
            let romance = cast.relationship.as_ref().map(|r| r.version);
            if cast.version == novel_core::cast::SCAN_VERSION
                && romance == Some(novel_core::romance::RELATIONSHIP_VERSION)
            {
                return Ok((cast, upto));
            }
        }
    }
    // Anyone the reader took off the graph is left out of the scan itself, and
    // anyone the reader manually added is injected so they get real counts and edges.
    let removed = with_store!(s => s.removed_people(book_id)).unwrap_or_default();
    let added = with_store!(s => s.added_people(book_id)).unwrap_or_default();
    let guard = cache().read().unwrap();
    let l = guard.get(path).ok_or("书未打开")?;
    let cast = novel_core::cast::scan_with_overrides(&l.text, &l.chapters, upto, &removed, &added);
    if let Ok(json) = serde_json::to_string(&cast) {
        let _ = with_store!(s => s.set_cast_cache(book_id, upto as i64, total, &json));
    }
    Ok((cast, upto))
}

/// Who is not a person here: the model's verdicts, and anyone the reader took
/// off or manually added to the graph, which outrank them.
fn verdicts_of(book_id: i64) -> Result<HashMap<String, bool>, String> {
    let mut verdicts: HashMap<String, bool> = with_store!(s => s.name_verdicts(book_id))
        .unwrap_or_default()
        .into_iter()
        .collect();
    for name in with_store!(s => s.removed_people(book_id)).unwrap_or_default() {
        verdicts.insert(name, false);
    }
    for name in with_store!(s => s.added_people(book_id)).unwrap_or_default() {
        verdicts.insert(name, true);
    }
    Ok(verdicts)
}

/// The lead of a scanned cast, by index: the one the relationship pass took
/// for the protagonist, or else the most mentioned.
fn lead_of(cast: &novel_core::cast::Cast) -> usize {
    cast.relationship
        .as_ref()
        .and_then(|r| cast.people.iter().position(|p| p.name == r.protagonist))
        .unwrap_or(0)
}

/// Take someone off a book's graph by hand, or put them back. The one in the
/// middle stays: the graph is drawn around them. Either way the book is
/// scanned again on the next look, the seats filled by the usual rules;
/// summaries and backgrounds already written are kept, by name.
pub fn remove_person(
    path: String,
    book_id: i64,
    up_to_chapter: i64,
    name: String,
    removed: bool,
) -> Result<(), String> {
    if removed {
        ensure_loaded(&path)?;
        let (cast, _) = scan_cached(&path, book_id, up_to_chapter)?;
        if cast.people.get(lead_of(&cast)).is_some_and(|p| p.name == name) {
            return Err("主角不能移除".into());
        }
    }
    with_store!(s => s.set_removed_person(book_id, &name, removed))
        .map_err(|e| format!("保存失败: {e}"))?;
    if removed {
        let _ = with_store!(s => s.set_added_person(book_id, &name, false));
    }
    with_store!(s => s.drop_cast_cache(book_id))
}

/// Manually add a character to a book's cast graph. Rejects names that do not
/// appear anywhere in the book text or are already present on the graph.
pub fn add_person(
    path: String,
    book_id: i64,
    up_to_chapter: i64,
    name: String,
    top: u32,
) -> Result<(), String> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err("请输入人物名字".into());
    }
    ensure_loaded(&path)?;

    // Check if the character already exists on the current graph (or was already added).
    let added = with_store!(s => s.added_people(book_id)).unwrap_or_default();
    if added.iter().any(|a| a == &name) {
        return Err("该人物已存在，无需重复添加".into());
    }
    let current = cast_graph(path.clone(), book_id, up_to_chapter, top)?;
    if current
        .people
        .iter()
        .any(|p| p.name == name || p.aliases.iter().any(|a| a == &name))
    {
        return Err("该人物已存在，无需重复添加".into());
    }

    // Verify the name appears at least once in the full book body.
    let exists_in_text = {
        let guard = cache().read().unwrap();
        let l = guard.get(&path).ok_or("书未打开")?;
        l.chapters
            .iter()
            .any(|ch| l.text[ch.body_start..ch.span.end].contains(&name))
    };
    if !exists_in_text {
        return Err("全文中未找到该人物名字".into());
    }

    with_store!(s => s.set_removed_person(book_id, &name, false))
        .map_err(|e| format!("保存失败: {e}"))?;
    with_store!(s => s.set_added_person(book_id, &name, true))
        .map_err(|e| format!("保存失败: {e}"))?;
    with_store!(s => s.drop_cast_cache(book_id))
}

/// The people taken off this book's graph by hand, to put back.
pub fn removed_people(book_id: i64) -> Result<Vec<String>, String> {
    with_store!(s => s.removed_people(book_id))
}

/// Who of the scanned cast the reader sees: the first `top` the model has not
/// thrown out, in the graph's own order, plus anyone the reader manually added.
fn shown(
    cast: &novel_core::cast::Cast,
    verdicts: &HashMap<String, bool>,
    added: &[String],
    top: u32,
) -> Vec<bool> {
    let mut seated = 0;
    cast.people
        .iter()
        .map(|p| {
            if added.iter().any(|a| a == &p.name) {
                return true;
            }
            let keep = *verdicts.get(&p.name).unwrap_or(&true) && seated < top as usize;
            if keep {
                seated += 1;
            }
            keep
        })
        .collect()
}

/// Scan the cast and relationships. Pure rules, no engine, no download —
/// then whatever the model has already ruled on for this book is laid over the
/// top: candidates it rejected are dropped along with their edges, and labels it
/// picked fill in the ones the rules left open. `top` is how many the reader
/// asked to see (3, 5 or 10).
pub fn cast_graph(
    path: String,
    book_id: i64,
    up_to_chapter: i64,
    top: u32,
) -> Result<CastGraph, String> {
    ensure_loaded(&path)?;
    let (cast, upto) = scan_cached(&path, book_id, up_to_chapter)?;

    let verdicts = verdicts_of(book_id)?;
    let added = with_store!(s => s.added_people(book_id)).unwrap_or_default();
    let summaries: HashMap<(String, String), String> =
        with_store!(s => s.relation_summaries(book_id))
            .unwrap_or_default()
            .into_iter()
            .map(|(a, b, l)| ((a, b), l))
            .collect();
    let backgrounds: HashMap<String, String> = with_store!(s => s.person_summaries(book_id))
        .unwrap_or_default()
        .into_iter()
        .collect();
    let sources = background_sources(book_id)?;

    // Renumber around anyone the model threw out, and anyone past `top`.
    let keep = shown(&cast, &verdicts, &added, top);
    let mut remap = vec![usize::MAX; cast.people.len()];
    let mut people: Vec<CastPerson> = Vec::new();
    for (i, p) in cast.people.iter().enumerate() {
        if !keep[i] {
            continue;
        }
        remap[i] = people.len();
        people.push(CastPerson {
            name: p.name.clone(),
            aliases: p.aliases.clone(),
            mentions: p.mentions,
            chapters: p.chapters,
            first_chapter: p.first_chapter as u32,
            // A verdict of "yes" settles it; only an unjudged one stays dim.
            uncertain: p.uncertain && !verdicts.contains_key(&p.name),
            background: backgrounds.get(&p.name).map(|b| first_paragraph(b)),
            background_source: sources
                .get(&p.name)
                .and_then(|(source, _)| source.as_deref())
                .and_then(source_label)
                .map(str::to_string),
            background_outdated: sources.get(&p.name).is_some_and(|(_, stale)| *stale),
            evidence: p
                .evidence
                .iter()
                .map(|(ch, t)| RelEvidence {
                    chapter: *ch as u32,
                    text: t.clone(),
                })
                .collect(),
            timeline: p.timeline.clone(),
        });
    }
    let edges = cast
        .edges
        .iter()
        .filter(|e| keep[e.a] && keep[e.b])
        .map(|e| {
            let (na, nb) = (&cast.people[e.a].name, &cast.people[e.b].name);
            CastRelation {
                a: remap[e.a] as u32,
                b: remap[e.b] as u32,
                weight: e.weight,
                // The model's prose summary, or None until it has written one. The
                // rule-layer's one-word label is no longer surfaced — every edge
                // now gets a full summary, whether or not the rules could guess.
                label: summaries.get(&(na.clone(), nb.clone())).cloned(),
                hints: e.hints.iter().map(|(w, c)| format!("{w}×{c}")).collect(),
                evidence: e
                    .evidence
                    .iter()
                    .map(|(ch, t)| RelEvidence {
                        chapter: *ch as u32,
                        text: t.clone(),
                    })
                    .collect(),
            }
        })
        .collect();
    let lead = lead_of(&cast);
    Ok(CastGraph {
        center: if keep.get(lead) == Some(&true) { remap[lead] as u32 } else { 0 },
        people,
        edges,
        upto: upto as u32,
    })
}

// ── 地点图 ───────────────────────────────────────────────────────────────────
//
// Where the book happens, counted like the cast (novel_core::places): the
// places, where each chapter is set, and the stages where the book changes
// maps. Trips between places are read off `setting` by the page, so a stage
// can show only its own.

#[derive(Debug, Clone)]
pub struct PlaceNode {
    pub name: String,
    pub mentions: u32,
    pub chapters: u32,
    pub first_chapter: u32,
    /// Scale of the place: 1 = building/spot, 2 = district/sect/school,
    /// 3 = city, 4 = province/region, 5 = country/realm, 6 = world/continent.
    pub rank: u8,
    /// Index into [`PlaceAtlas::places`] of the place this one is inside.
    pub parent: Option<u32>,
    /// Chapters the story is set here.
    pub settings: u32,
    /// The leads seen most in the chapters set here.
    pub people: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct PlaceStage {
    /// First and last chapter, inclusive.
    pub from: u32,
    pub to: u32,
    /// What the stage is named by, by index into [`PlaceAtlas::places`].
    pub area: u32,
    /// The places said most here and least elsewhere, `area` first.
    pub spots: Vec<u32>,
}

#[derive(Debug, Clone)]
pub struct PlaceAtlas {
    pub places: Vec<PlaceNode>,
    pub stages: Vec<PlaceStage>,
    /// Per chapter: where it is set, by index into `places`, or -1.
    pub setting: Vec<i32>,
    pub upto: u32,
    /// Place names the reader removed by hand, so they can be restored.
    pub removed: Vec<String>,
}

/// The place graph, built once and kept against the book like the cast. It
/// leans on the cast scan to keep people's names out, so a first look scans
/// the cast too if the people graph never has.
pub fn place_atlas(path: String, book_id: i64, up_to_chapter: i64) -> Result<PlaceAtlas, String> {
    ensure_loaded(&path)?;
    let (upto, total) = {
        let guard = cache().read().unwrap();
        let l = guard.get(&path).ok_or("书未打开")?;
        (scan_span(l, up_to_chapter), l.chapters.len() as i64)
    };
    let removed = with_store!(s => s.removed_places(book_id)).unwrap_or_default();
    let version = novel_core::places::PLACE_VERSION as i64;
    let hit = with_store!(s => s.place_cache(book_id, upto as i64, total, version))
        .ok()
        .flatten()
        .and_then(|json| serde_json::from_str::<novel_core::places::Atlas>(&json).ok());
    let atlas = match hit {
        Some(atlas) => atlas,
        None => {
            let (cast, _) = scan_cached(&path, book_id, up_to_chapter)?;
            let guard = cache().read().unwrap();
            let l = guard.get(&path).ok_or("书未打开")?;
            // A cast cached before it kept its ranked names: count them again.
            let ranked = if cast.ranked.is_empty() {
                novel_core::cast::scan_ranked(&l.text, &l.chapters, upto)
                    .into_iter()
                    .map(|p| (p.name, p.aliases))
                    .collect()
            } else {
                cast.ranked
            };
            let atlas = novel_core::places::scan_without(&l.text, &l.chapters, upto, &ranked, &removed);
            drop(guard);
            if let Ok(json) = serde_json::to_string(&atlas) {
                let _ = with_store!(s => s.set_place_cache(book_id, upto as i64, total, version, &json));
            }
            atlas
        }
    };
    // Anyone the model or the reader said is not a person stays off.
    let verdicts = verdicts_of(book_id)?;
    Ok(PlaceAtlas {
        places: atlas
            .places
            .into_iter()
            .map(|p| PlaceNode {
                name: p.name,
                mentions: p.mentions,
                chapters: p.chapters,
                first_chapter: p.first_chapter as u32,
                rank: p.rank,
                parent: p.parent.map(|i| i as u32),
                settings: p.settings,
                people: p
                    .people
                    .into_iter()
                    .map(|(name, _)| name)
                    .filter(|name| *verdicts.get(name).unwrap_or(&true))
                    .collect(),
            })
            .collect(),
        stages: atlas
            .stages
            .into_iter()
            .map(|s| PlaceStage {
                from: s.from as u32,
                to: s.to as u32,
                area: s.area as u32,
                spots: s.spots.into_iter().map(|(i, _)| i as u32).collect(),
            })
            .collect(),
        setting: atlas.setting.iter().map(|s| s.map_or(-1, |i| i as i32)).collect(),
        upto: upto as u32,
        removed,
    })
}

/// Take a place off a book's place graph by hand, or put it back.
pub fn remove_place(book_id: i64, name: String, removed: bool) -> Result<(), String> {
    with_store!(s => s.set_removed_place(book_id, &name, removed))
        .map_err(|e| format!("保存失败: {e}"))?;
    with_store!(s => s.drop_place_cache(book_id))
}

/// A book's genre tags, and the chapter its reader is in: where 章间立绘
/// takes its scene from, and where it starts drawing.
pub(crate) fn plate_context(book_id: i64) -> Result<(Vec<String>, usize), String> {
    let tags = with_store!(s => s.genre_tags(book_id))?
        .unwrap_or_default()
        .split('、')
        .filter(|t| !t.is_empty())
        .map(str::to_string)
        .collect();
    let (chapter, _) = with_store!(s => s.progress(book_id))?;
    Ok((tags, chapter.max(0) as usize))
}

/// Extract a single character's visual traits and book genre tags for 人物立绘.
pub(crate) fn character_portrait_features(
    path: &str,
    book_id: i64,
    names: &[String],
) -> Result<(Vec<String>, novel_core::interlude::CharacterProfile), String> {
    ensure_loaded(path)?;
    let (tags, _) = plate_context(book_id)?;
    let guard = cache().read().unwrap();
    let l = guard.get(path).ok_or("书未打开")?;
    let profile = novel_core::interlude::character_profile(&l.text, &l.chapters, names);
    Ok((tags, profile))
}

/// How many leads 章间立绘 takes turns between, from the top of the roster.
const PLATE_LEADS: usize = 8;

/// 章间立绘's plan for a book: what to draw after which chapters, and the
/// leads its people are, by index. The leads are the whole book's roster, the
/// same cached scan 扫书报告 reads, less anyone the model has ruled is not a
/// person; [`novel_core::interlude`] only ever reads text before each plate.
pub(crate) fn plate_plan(
    path: &str,
    book_id: i64,
    every: usize,
) -> Result<(Vec<novel_core::interlude::Plate>, Vec<Vec<String>>), String> {
    ensure_loaded(path)?;
    let last_chapter = {
        let guard = cache().read().unwrap();
        let l = guard.get(path).ok_or("书未打开")?;
        l.chapters.len().saturating_sub(1) as i64
    };
    let (cast, _) = scan_cached(path, book_id, last_chapter)?;
    let verdicts = verdicts_of(book_id)?;
    let leads: Vec<Vec<String>> = cast
        .people
        .iter()
        .filter(|p| *verdicts.get(&p.name).unwrap_or(&true))
        .take(PLATE_LEADS)
        .map(|p| std::iter::once(p.name.clone()).chain(p.aliases.iter().cloned()).collect())
        .collect();
    let guard = cache().read().unwrap();
    let l = guard.get(path).ok_or("书未打开")?;
    let plan = novel_core::interlude::plan(&l.text, &l.chapters, &leads, every);
    Ok((plan, leads))
}

/// The pre-reading relationship structure always scans the whole available
/// book. It uses the same cached cast pass as the graph, but reads the larger
/// internal roster before the graph UI trims it to ten people.
pub fn relationship_structure(
    path: String,
    book_id: i64,
) -> Result<RelationshipStructureInfo, String> {
    ensure_loaded(&path)?;
    let last_chapter = {
        let guard = cache().read().unwrap();
        guard
            .get(&path)
            .map(|loaded| loaded.chapters.len().saturating_sub(1) as i64)
            .ok_or("书未打开")?
    };
    let (cast, _) = scan_cached(&path, book_id, last_chapter)?;
    let report = cast
        .relationship
        .ok_or_else(|| "关系结构尚未生成".to_string())?;
    let evidence = |evidence: novel_core::romance::RelationshipEvidence| RelationshipEvidenceInfo {
        chapter: evidence.chapter as u32,
        person: evidence.person,
        kind: evidence.kind,
        text: evidence.text,
    };
    Ok(RelationshipStructureInfo {
        label: report.label,
        reason: report.reason,
        confidence: report.confidence,
        protagonist: report.protagonist,
        analyzed_chapters: report.analyzed_chapters as u32,
        candidate_count: report.candidate_count as u32,
        people: report
            .people
            .into_iter()
            .map(|person| RelationshipPersonInfo {
                name: person.name,
                status: person.status,
                evidence: person.evidence.into_iter().map(evidence).collect(),
            })
            .collect(),
        group_evidence: report.group_evidence.into_iter().map(evidence).collect(),
    })
}

/// Candidates sitting in the density band, with a sentence apiece — what the
/// model is asked to rule on. Already-judged names are not asked about twice,
/// and nobody who cannot reach the first `top`: one with `top` people ahead
/// that are surely kept.
pub(crate) fn unjudged_names(
    path: &str,
    book_id: i64,
    up_to_chapter: i64,
    top: u32,
) -> Result<Vec<(String, String)>, String> {
    let (cast, _) = scan_cached(path, book_id, up_to_chapter)?;
    let judged = verdicts_of(book_id)?;
    let mut sure_ahead = 0;
    let reachable: Vec<bool> = cast
        .people
        .iter()
        .map(|p| {
            let reach = sure_ahead < top as usize;
            if judged.get(&p.name).copied().unwrap_or(!p.uncertain) {
                sure_ahead += 1;
            }
            reach
        })
        .collect();
    Ok(cast
        .people
        .iter()
        .enumerate()
        .filter(|&(i, p)| reachable[i] && p.uncertain && !judged.contains_key(&p.name))
        .map(|(_, p)| {
            let sample = cast
                .edges
                .iter()
                .find(|e| {
                    (cast.people[e.a].name == p.name || cast.people[e.b].name == p.name)
                        && !e.evidence.is_empty()
                })
                .map(|e| e.evidence[0].1.clone())
                .unwrap_or_default();
            (p.name.clone(), sample)
        })
        .collect())
}

/// Every edge the model has not summarized yet, each with its two names and
/// evidence sentences — exactly what the summarizer needs and nothing it does
/// not. Unlike the old label pass, this returns *all* top edges (the rules'
/// one-word guess is no longer a shortcut): each pair earns a full summary.
/// Recomputed from the same scan so the model layer never trusts a stale graph
/// handed across the bridge.
pub(crate) fn residual_relations(
    path: &str,
    book_id: i64,
    up_to_chapter: i64,
    top: u32,
) -> Result<Vec<(String, String, Vec<(usize, String)>)>, String> {
    let (cast, _) = scan_cached(path, book_id, up_to_chapter)?;
    let done: HashMap<(String, String), String> = with_store!(s => s.relation_summaries(book_id))
        .unwrap_or_default()
        .into_iter()
        .map(|(a, b, l)| ((a, b), l))
        .collect();
    // An edge to a word the model threw out is never drawn: 冬日重现's 周围 had
    // five of them summarized for nothing.
    let verdicts = verdicts_of(book_id)?;
    let added = with_store!(s => s.added_people(book_id)).unwrap_or_default();
    let seen = shown(&cast, &verdicts, &added, top);
    let kept = |i: usize| seen[i];
    Ok(cast
        .edges
        .iter()
        .filter(|e| {
            kept(e.a)
                && kept(e.b)
                && !done.contains_key(&(cast.people[e.a].name.clone(), cast.people[e.b].name.clone()))
        })
        .map(|e| {
            (
                cast.people[e.a].name.clone(),
                cast.people[e.b].name.clone(),
                e.evidence.iter().map(|(c, t)| (*c, t.clone())).collect(),
            )
        })
        .collect())
}

/// A background written before sources were recorded came from the older,
/// cruder sentence sample and is worth writing again. Every one since is
/// read from the same sampled sentences, so nothing newer makes it stale.
fn background_outdated(source: Option<&str>) -> bool {
    source.is_none()
}

/// Every background is now read from the person's sampled sentences. Those
/// stored as `summaries` or `mixed` carried a second paragraph of story read
/// from the chapter summaries; [`first_paragraph`] drops it on display, and
/// what is left was written from the sentences too.
fn source_label(source: &str) -> Option<&'static str> {
    match source {
        "summaries" | "mixed" | "sentences" => Some("原文摘句"),
        _ => None,
    }
}

/// The 为人 paragraph of a stored background. The story paragraph the
/// chapter summaries used to add read as scenes picked at random — a line here,
/// a line there, never the main thread — so it is no longer written or shown.
fn first_paragraph(background: &str) -> String {
    background.split('\n').next().unwrap_or("").trim().to_string()
}

/// Per character with a background: (source, outdated).
fn background_sources(book_id: i64) -> Result<HashMap<String, (Option<String>, bool)>, String> {
    Ok(with_store!(s => s.person_summary_sources(book_id))
        .unwrap_or_default()
        .into_iter()
        .map(|(name, source, _)| {
            let stale = background_outdated(source.as_deref());
            (name, (source, stale))
        })
        .collect())
}

/// Every character the model has not written a background for — or whose
/// background could now be written from better material — each with their
/// aliases and their sampled sentences. Recomputed from the same scan, so the
/// model layer never works off a graph handed across the bridge and gone stale.
pub(crate) fn residual_people(
    path: &str,
    book_id: i64,
    up_to_chapter: i64,
    top: u32,
) -> Result<Vec<(String, Vec<String>, Vec<(usize, String)>)>, String> {
    let (cast, _) = scan_cached(path, book_id, up_to_chapter)?;
    let sources = background_sources(book_id)?;
    // Anyone the model has already thrown out is not worth a biography.
    let verdicts = verdicts_of(book_id)?;
    let added = with_store!(s => s.added_people(book_id)).unwrap_or_default();
    let seen = shown(&cast, &verdicts, &added, top);
    Ok(cast
        .people
        .iter()
        .enumerate()
        .filter(|&(i, p)| seen[i] && sources.get(&p.name).is_none_or(|(_, stale)| *stale))
        .map(|(i, p)| (p.name.clone(), p.aliases.clone(), lead_sentences(&cast, i)))
        .collect())
}

/// Below this many, a person's lead sentences are too few to say how they
/// are, and all their sentences go to the model as before.
const MIN_LEAD_SENTENCES: usize = 20;

/// The person's sampled sentences where they come before anyone else in the
/// cast: a sentence that names someone else first is mostly about that one.
/// Fed those, the model put other people's deeds on the person half as often
/// (路青怜 died 保护顾秋绵和路青怜, 张浚 fought 在岳飞麾下), measured over
/// three runs of 20 people in 冬日重现 and 绍宋; 49 to 68 of 70 are kept.
fn lead_sentences(cast: &novel_core::cast::Cast, i: usize) -> Vec<(usize, String)> {
    let p = &cast.people[i];
    let mine: Vec<&str> = std::iter::once(p.name.as_str())
        .chain(p.aliases.iter().map(String::as_str))
        .filter(|n| !n.is_empty())
        .collect();
    // A name inside one of theirs, or theirs inside it (述桐, 老宋), is them.
    let others: Vec<&str> = cast
        .people
        .iter()
        .enumerate()
        .filter(|&(j, _)| j != i)
        .flat_map(|(_, q)| std::iter::once(q.name.as_str()).chain(q.aliases.iter().map(String::as_str)))
        .filter(|n| !n.is_empty() && !mine.iter().any(|m| m.contains(n) || n.contains(m)))
        .collect();
    let first = |t: &str, names: &[&str]| names.iter().filter_map(|n| t.find(n)).min();
    let lead: Vec<(usize, String)> = p
        .evidence
        .iter()
        .filter(|(_, t)| match (first(t, &mine), first(t, &others)) {
            (Some(me), Some(them)) => me < them,
            (Some(_), None) => true,
            (None, _) => false,
        })
        .cloned()
        .collect();
    if lead.len() >= MIN_LEAD_SENTENCES {
        lead
    } else {
        p.evidence.clone()
    }
}

/// Persist one model-written character background.
pub(crate) fn remember_person(
    book_id: i64,
    name: &str,
    summary: &str,
    source: &str,
    basis: usize,
) -> Result<(), String> {
    with_store!(s => s.set_person_summary(book_id, name, summary, source, basis as i64))
        .map_err(|e| format!("保存人物背景失败: {e}"))
}

/// Persist one model-written relationship summary.
pub(crate) fn remember_relation(
    book_id: i64,
    a: &str,
    b: &str,
    summary: &str,
) -> Result<(), String> {
    with_store!(s => s.set_relation_summary(book_id, a, b, summary))
        .map_err(|e| format!("保存关系总结失败: {e}"))
}

/// Persist one model verdict on whether a candidate is a person at all.
pub(crate) fn remember_name(book_id: i64, name: &str, is_person: bool) -> Result<(), String> {
    with_store!(s => s.set_name_verdict(book_id, name, is_person))
        .map_err(|e| format!("保存人名判定失败: {e}"))
}

/// Drop the cached graph and every model verdict attached to this book.
pub fn forget_cast(book_id: i64) -> Result<(), String> {
    with_store!(s => s.drop_cast(book_id)).map_err(|e| format!("清除图谱缓存失败: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_title_closing_a_chapter_is_not_handed_to_the_model() {
        // 陈二狗, and 九州 with the next volume's blurb under its title.
        assert_eq!(without_closing_title("他走了。\n谁拿谁的流年？\n第4卷 那一束狗尾巴草\n"), "他走了。\n谁拿谁的流年？\n");
        assert_eq!(without_closing_title("他走了。\n第六章 狂奴之血(6)>>\n内容简介：\n大幕拉开。"), "他走了。\n");
        assert_eq!(without_closing_title("他走了。\n（本卷终）\n第十二卷 出神记"), "他走了。\n（本卷终）\n");
        assert_eq!(without_closing_title("他走了。\n第三卷\n第一章"), "他走了。\n");
        // A sentence, a title too far back to close anything, a chapter of nothing else.
        let sentence = "他走了。\n第二回合，他退了。";
        assert_eq!(without_closing_title(sentence), sentence);
        let far = "第一节\n甲。\n乙。\n丙。\n丁。";
        assert_eq!(without_closing_title(far), far);
        assert_eq!(without_closing_title("第八百一十一节：无更"), "第八百一十一节：无更");
    }

    fn cast(people: &[(&str, &[&str])], lines: &[&str]) -> novel_core::cast::Cast {
        let people: Vec<serde_json::Value> = people
            .iter()
            .enumerate()
            .map(|(i, (name, aliases))| {
                let evidence: Vec<(usize, String)> = if i == 0 {
                    lines.iter().enumerate().map(|(c, t)| (c, t.to_string())).collect()
                } else {
                    vec![]
                };
                serde_json::json!({"name": name, "aliases": aliases, "mentions": 100,
                    "chapters": 10, "first_chapter": 0, "uncertain": false, "evidence": evidence})
            })
            .collect();
        serde_json::from_value(serde_json::json!({"people": people, "edges": []})).unwrap()
    }

    #[test]
    fn a_background_reads_the_sentences_the_person_leads() {
        let mut lines = vec!["路青怜骑车回家。"; 20];
        lines.push("顾秋绵拉着路青怜去吃饭。");
        lines.push("青怜看了张述桐一眼。");
        let c = cast(&[("路青怜", &["青怜"]), ("顾秋绵", &[]), ("张述桐", &["述桐"])], &lines);
        let kept = lead_sentences(&c, 0);
        assert_eq!(kept.len(), 21);
        assert!(kept.iter().all(|(_, t)| !t.starts_with("顾秋绵")));
        assert!(kept.iter().any(|(_, t)| t.starts_with("青怜")));
    }

    #[test]
    fn too_few_lead_sentences_keep_them_all() {
        let mut lines = vec!["顾秋绵拉着路青怜去吃饭。"; 10];
        lines.extend(vec!["路青怜骑车回家。"; 10]);
        let c = cast(&[("路青怜", &[]), ("顾秋绵", &[])], &lines);
        assert_eq!(lead_sentences(&c, 0).len(), 20);
    }

    #[test]
    fn a_name_inside_the_persons_own_is_not_someone_else() {
        // 宋南山 also goes by 老宋; a 宋 standing for someone else must not
        // count against him when it is his own name.
        let lines = vec!["老宋点了根烟。"; 20];
        let c = cast(&[("宋南山", &["老宋"]), ("宋", &[])], &lines);
        assert_eq!(lead_sentences(&c, 0).len(), 20);
    }
}
