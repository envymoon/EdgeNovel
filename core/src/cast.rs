//! Who is in this book, and who stands with whom — by counting, not by asking
//! a model to read it.
//!
//! The one truly regular structure in a web novel is dialogue attribution:
//! 「……」吕树说道。 Names are seeded from whatever stands before a speech
//! verb, then validated against the whole text by statistics — a real name
//! recurs, and it recurs in varied company, while a fragment like 树笑 cut out
//! of 吕树笑道 has 吕 welded to its left forever. Relationships are sentence
//! co-occurrence counts, with appellation words (师父、夫人、哥哥) collected as
//! typed hints, and every edge keeps its evidence sentences verbatim. A model
//! may later turn one edge's evidence into a label picked from a closed set;
//! nothing in this module asks a model anything.

use crate::book::Chapter;
use std::collections::{HashMap, HashSet};

#[derive(serde::Serialize, serde::Deserialize)]
pub struct Person {
    pub name: String,
    /// Shorter forms folded into this person (吕小鱼 ← 小鱼). Conservative:
    /// only the bare given name, and only when exactly one full name claims it.
    pub aliases: Vec<String>,
    pub mentions: u32,
    /// Distinct chapters the person appears in — spread is what separates a
    /// lead from a one-arc walk-on with the same total count.
    pub chapters: u32,
    pub first_chapter: usize,
    /// Statistics put this one in the band where they stop discriminating, and
    /// a model should be asked whether it is a person at all. See [`DENSITY_SURE`].
    pub uncertain: bool,
    /// (chapter, sentence) — a sample of this person's own sentences, spread
    /// across the scanned range and ranked toward the ones that say who they
    /// are. The raw material 人物背景 is written from, and shown to the reader
    /// beside it. See [`BACKGROUND_CUES`].
    #[serde(default)]
    pub evidence: Vec<(usize, String)>,
    /// Mention counts per equal-chapter bucket across the scanned range, for
    /// the character appearance view.
    #[serde(default)]
    pub timeline: Vec<u32>,
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct Edge {
    /// Indices into [`Cast::people`].
    pub a: usize,
    pub b: usize,
    /// Sharing a sentence counts double sharing a paragraph.
    pub weight: u32,
    /// Appellation words seen in the pair's shared sentences, with counts.
    pub hints: Vec<(String, u32)>,
    /// The relationship label the hints settle on their own (师徒, 夫妻恋人…),
    /// or None when the hints are absent, ambiguous, or split — those are the
    /// edges the model earns its keep on. See [`crate::relation`].
    pub label: Option<String>,
    /// (chapter, sentence) — the raw material any claim about this pair rests
    /// on. Shown to the reader, and later handed to the labelling model.
    pub evidence: Vec<(usize, String)>,
}

#[derive(serde::Serialize, serde::Deserialize)]
pub struct Cast {
    pub people: Vec<Person>,
    pub edges: Vec<Edge>,
    /// Whole-book relationship structure computed from the larger internal
    /// roster before the graph UI trims it to ten people.
    #[serde(default)]
    pub relationship: Option<crate::romance::RelationshipReport>,
    /// The [`SCAN_VERSION`] that produced this. A cache reader compares it and
    /// rebuilds on mismatch. `#[serde(default)]` reads pre-versioning rows as 0.
    #[serde(default)]
    pub version: u32,
    /// Everyone the scan ranked before the graph was trimmed to
    /// [`TOP_CAST`], name and aliases, most mentioned first: what
    /// [`crate::places`] keeps out of its place names. Empty in a graph
    /// cached before this was kept.
    #[serde(default)]
    pub ranked: Vec<(String, Vec<String>)>,
}

/// Mentions per chapter-appeared-in. A character is met repeatedly inside the
/// chapters they are in; a stray common word is sprinkled thinly across the
/// whole book. Measured over 剑来 and 元尊:
///
/// | 伸手 2.05 | 比如 1.72 | 后者 1.56 | 回头 1.39 | 先前 2.17 | 自言自语 1.00 |
/// | 稚圭 3.66 | 杨老头 4.53 | 吕松长老 2.50 | 苏婉 3.25 | 陈平安 39.8 |
///
/// The worst impostor (先前, 2.17) and the thinnest real character (吕松长老,
/// 2.50) are 0.33 apart, which is far too narrow to put a verdict on. So the
/// numbers only decide the easy ends: below [`DENSITY_FLOOR`] nothing real has
/// ever landed, above [`DENSITY_SURE`] no impostor has. The band between them is
/// handed to the model, one closed yes/no per candidate.
const DENSITY_FLOOR: f32 = 1.2;
const DENSITY_SURE: f32 = 4.0;

const MIN_MENTIONS: u32 = 6;
const MAX_CAST: usize = 40;
const MIN_EDGE: u32 = 3;
const MAX_EDGES: usize = 80;
/// A single edge keeps up to this many co-occurrence sentences. The rules only
/// ever read the first few, but the labelling model is handed the whole set and
/// judges them together in one pass — thin context was what left half the graph
/// 不明, and reading them a batch at a time made it misread evolving bonds.
///
/// Sized against the engine's window rather than guessed. Measured on the real
/// engine (Qwen3-0.6B-Q8_0, `-c 8192`): Chinese runs 1.32 chars per token, and
/// forty sampled sentences made a 2221-token prompt — 44% of the window, with
/// 1400 reserved for the answer. The budget for evidence is therefore about
/// 6200 tokens; at the worst case every sentence hits the 110-char clip and
/// costs ~87, so seventy of them still fit with room to spare. Feeding more is
/// nearly free besides: the engine reads a prompt at ~10k tokens/s and writes at
/// ~150, so tripling the evidence cost about a second per summary. Forty was
/// leaving the window three-fifths empty, and a sample that thin is why a
/// character read as "局部片段".
const MAX_EVIDENCE: usize = 70;

/// The graph a reader sees: the few leads whose relationships are worth building
/// well, not everyone the scan can name. Kept small on purpose — with a handful
/// of pairs the model can afford to read dozens of scenes per pair.
pub const TOP_CAST: usize = 10;

/// Of the [`TOP_CAST`] slots, this many go to the highest whole-book mention
/// counts — the perennial leads. The rest are reserved for the opening cast (see
/// [`prune`]): the most-mentioned characters who *debut early*. The reserve was
/// four, from a time when the extraction missed 齐静春 entirely and only his
/// 首现第12章 could rescue him; once the cast is extracted properly he is 6th by
/// count on his own, and four reserved slots stop being a rescue and start being
/// a tax — on 剑来 they seated 白衣 (357) over 李宝瓶 (691), and on 元尊 they
/// seated 柳溪 (129) over 顾红衣 (374). Two still covers the martyr-mentor case
/// and costs no lead: measured across `bad/`, going 6→8 only ever traded a minor
/// early character for a more-mentioned one.
const PRIMARY_BY_COUNT: usize = 8;

/// A character debuts "in the opening" if their first chapter is within this
/// fraction of the book (1/20 = the first 5%), floored so short books still get a
/// usable window. The opening arc is where a story installs the cast a reader
/// bonds with; a martyr-mentor like 齐静春 lives entirely there.
const EARLY_FRACTION: usize = 20;
const EARLY_FLOOR: usize = 40;

/// Bumped whenever a scan-shape change (cast size, evidence depth, fields) makes
/// an older cached `Cast` wrong to reuse. `scan_cached` treats a mismatch as a
/// miss and rebuilds, so a new binary never serves a graph built by the old one.
pub const SCAN_VERSION: u32 = 28;
pub const TIMELINE_BUCKETS: usize = 24;

/// Verbs that attribute speech. The name stands directly before the verb
/// cluster; manner characters that slip into the run (吕树笑道) are cleaned up
/// by the statistics, not by enumerating adverbs.
const SPEECH: &[char] = &[
    '说', '道', '问', '喊', '叫', '骂', '答', '叹', '喝', '吼', '嚷',
];

/// Words whose object is a person: 和X、对X、找X、陪X. A person is something
/// other people act upon; a gesture or manner word (抬手, 偏头, 含笑) never is.
/// This is the one feature measured to separate them cleanly — see
/// [`OBJECT_FLOOR`].
const OBJECT_CUE: &[char] = &[
    '和', '与', '跟', '对', '给', '被', '让', '向', '替', '找', '问', '同', '陪',
];

/// Mentions a candidate needs before the person test in [`select`] is allowed to
/// judge it. The test is a *rate*, and a rate needs a sample: at 3% a genuine
/// minor character can easily miss twenty tosses in a row. Set where the words
/// that actually damage a graph live — the ones frequent enough to take a top
/// slot (抬手 567, 不知 363, 神色 296, 不必 186, 偏头 169) — and below it the
/// island and variety filters decide alone, as they did before.
const OBJECT_FLOOR: u32 = 120;

/// 知道、听说、请问、天道… — compounds where the verb char is not speech.
fn false_friend(pre: char, verb: char) -> bool {
    match verb {
        '道' => "知难街味力报频赛轨管大天正邪古王霸".contains(pre),
        '说' => "听据传小述诉胡瞎乱虽".contains(pre),
        '问' => "请询疑学访慰顾".contains(pre),
        '叫' => "惨尖嚎".contains(pre),
        _ => false,
    }
}

/// What may follow the verb for it to read as attribution. 吕树道： yes,
/// 吕树道破 no.
fn after_ok(c: Option<char>) -> bool {
    match c {
        None => true,
        Some(c) => "：:，。！？；…、\"“”「」『』‘’'—\n）)".contains(c),
    }
}

fn is_cjk(c: char) -> bool {
    matches!(c, '\u{4E00}'..='\u{9FFF}' | '\u{3400}'..='\u{4DBF}')
}

/// Common surnames — used only to decide whether a longer candidate is shaped
/// like a full name (for alias folding), never to find names: plenty of real
/// characters (白兔, 罐头, 大王) carry no surname at all.
pub(crate) const SURNAMES: &str = "李王张刘陈杨赵黄周吴徐孙胡朱高林何郭马罗梁宋郑谢韩唐冯于董萧程曹袁邓许\
傅沈曾彭吕苏卢蒋蔡贾丁魏薛叶阎余潘杜戴夏钟汪田任姜范方石姚谭廖邹熊金陆郝孔白崔康毛邱秦江史顾\
侯邵孟龙万段雷钱汤尹黎易常武乔贺赖龚文洪庄严牛温季莫翟安路姬秋楚燕冷宁凌霍虞柳祁纪管卫花柯房\
夜风云顾墨聂沐齐\
简米仇闵祝俞章鲁葛韦倪滕殷骆尤艾鲍岳晏卓栾苗饶窦阮隋詹甄狄褚牟冉戚寇欧裴邢喻蔺邬伍";

pub(crate) const COMPOUND_SURNAMES: &[&str] = &[
    "慕容", "欧阳", "上官", "司马", "诸葛", "东方", "西门", "独孤", "南宫", "夏侯", "皇甫", "尉迟",
    "令狐", "长孙", "宇文", "轩辕", "百里", "呼延", "端木", "司徒", "司空", "公孙", "北堂", "东郭",
    "申屠",
    "闻人",
    "澹台",
    "太史",
    "宗政",
    "濮阳",
];

/// Honorifics that attach to a surname to name a person indirectly (齐先生,
/// 苏姑娘). A candidate ending in one of these, whose surname matches exactly one
/// full name, is that person under a courtesy title — not a separate character.
///
/// 老师/叔/姨 stay out: 徐老师 in 冬日重现 is 徐芷若's mother, and the
/// uniqueness guard cannot see a parent who is never named in full.
const TITLES: &[&str] = &[
    "先生", "公子", "姑娘", "老爷", "少爷", "大人", "前辈", "夫人", "娘子", "道长", "真人", "大师",
    "掌柜", "师傅", "老板", "老祖", "宗主", "掌门", "官家",
];

/// Titles only one person holds at a time: the reigning emperor is 官家. A
/// 姓+官家 whose surname several full names share still folds into the one who
/// outweighs every other [`TITLE_DOMINANCE`] times over — 绍宋's 赵官家 is 赵玖
/// (4975 mentions), not 赵鼎 (569). Tried on every title, it seated 白姑娘 on
/// 大秦帝国's 白起 and 叶老爷 on 官路商途's 叶建斌: a 先生 or a 姑娘 is anyone.
const SOVEREIGN: &[&str] = &["官家"];
const TITLE_DOMINANCE: u32 = 5;

/// What a surname turns into a role rather than a name (宋老师, 徐叔): never a
/// rival host when 老宋 looks for the full name it stands for.
const ROLE_TAILS: &[&str] = &["老师", "同学", "叔", "姨", "伯", "哥", "姐", "总", "队", "局", "警官"];

/// Affectionate suffixes that follow the last character of a given name (觉哥,
/// 树兄). Longest first so 哥哥 is stripped whole.
const KIN_SUFFIXES: &[&str] = &["哥哥", "姐姐", "哥", "兄", "姐", "弟", "妹"];

/// Characters that make X哥/X姐 a kinship or rank word (大哥, 表姐, 师兄)
/// rather than a nickname cut from someone's given name.
const NOT_A_GIVEN_CHAR: &str = "大小老阿表堂师学二三四五六七八九十";

/// Characters that doubled make a kinship word, not a pet name (姑姑, 婆婆, 娃娃).
const KIN_DOUBLED: &str = "姑婆爷奶公爹妈娘爸叔舅姨伯哥姐弟妹娃";

/// 苏如雪 is shaped like a full name; 请继续 is not — and only something
/// shaped like a full name may claim a shorter candidate's occurrences.
fn full_name_shaped(name: &str) -> bool {
    match name.chars().count() {
        3 => name.chars().next().is_some_and(|c| SURNAMES.contains(c)),
        4 => COMPOUND_SURNAMES.iter().any(|s| name.starts_with(s)),
        _ => false,
    }
}

/// Two-character Chinese names are too common a shape to accept on spelling
/// alone, but a very frequent candidate that repeatedly stands by itself, is
/// acted upon, and ends cleanly is still a person. This recovers names such as
/// 张雅 without admitting prose fragments such as 张开.
fn strong_two_char_name(name: &str, st: &Stat, standalone: u32) -> bool {
    let mut chars = name.chars();
    let Some(surname) = chars.next() else {
        return false;
    };
    chars.next().is_some()
        && chars.next().is_none()
        && SURNAMES.contains(surname)
        && standalone >= OBJECT_FLOOR
        && st.boundary * 3 >= standalone
        && st.boundary_r * 10 >= standalone
        && st.object * 20 >= standalone
}

/// Characters that occur inside running prose constantly and inside names
/// essentially never. Precision-first: a char earns its place here only if the
/// flood of fragments it would admit costs more than the rare name it costs us
/// (so 然 and 如 are absent — 安然 and 如雪 are real names).
///
/// 不 was here and cost us a whole book: 世子很凶's lead 许不令 (18085 mentions)
/// never became a candidate, so the graph was built out of gesture words. Names
/// carrying 不 are a common 网文 shape (许不令, 楚不凡, 令狐不败) and the fragments
/// 不 admits are caught downstream by the island test — measured across the seven
/// books in `bad/`, removing it changed nothing except rescuing 许不令.
const NEVER_IN_A_NAME: &str = "我你他她它您咱谁的了着过吧吗呢啊呀哦嘛么和与或及被把将向对从却便就\
才刚这那哪每某各都也又还再很更最只太是有在来去到会能要让没别一二两三四五六七八九十百千万几\
人声里中时候什怎为因所虽当随";

/// 中 floods the seeds with 其中, 之中, 心中 — but closing a surname-led
/// three-character name it is a given-name character like any other: 绍宋's
/// 杨沂中 (1156 mentions) was never a candidate.
fn middle_in_full_name(s: &str) -> bool {
    full_name_shaped(s)
        && s.ends_with('中')
        && s.chars().count() == 3
        && !s.chars().take(2).any(|c| NEVER_IN_A_NAME.contains(c))
}

/// 有, 七, 九 flood the seeds as 有些, 七个, 九成 — but after a surname, inside a
/// full name, they are given-name characters like any other. 斩神's lead 林七夜
/// (23900 mentions), 择天记's 徐有容 and 天才医生's 王九九 were never candidates,
/// and neither was 闻人牧月, whose surname carries 人 — nor 陈二狗 (5046
/// mentions), the name his book is called by.
const GIVEN_NAME_ONLY: &str = "有一二三五七九千万";

/// The part of a full name after the surname: 慕婉 of 李慕婉, 如月 of 纳兰如月.
pub(crate) fn given_name(name: &str) -> Option<&str> {
    match COMPOUND_SURNAMES.iter().find(|c| name.starts_with(*c)) {
        Some(c) if name.chars().count() == 4 => Some(&name[c.len()..]),
        Some(_) => None,
        None => {
            let mut cs = name.chars();
            match (cs.next(), cs.clone().count()) {
                (Some(c), 2) if SURNAMES.contains(c) => Some(cs.as_str()),
                _ => None,
            }
        }
    }
}

/// 安姐姐, 苏姑娘, 王老师: a surname and what people call her, not a given name.
pub(crate) fn titled(name: &str) -> bool {
    TITLES.iter().chain(ROLE_TAILS).chain(&["小姐", "仙子"]).any(|t| name.ends_with(t))
}

/// 异世之凤流大法师's lead 龙一 (25333 mentions) never became a candidate. Two
/// characters ending in a numeral are mostly words, so these are the ones a
/// surname can also start: 周一, 高三, 万一, 单一.
const NUMERAL_WORDS: &[&str] = &[
    "周一", "周二", "周三", "周五", "周七", "高一", "高二", "高三", "万一", "万三", "万五", "万七",
    "万九", "万千", "单一", "任一", "于一", "方一", "同一", "专一", "时一", "金一", "千万", "百万",
    "安一", "童一",
];

fn numeral_given_name(s: &str) -> bool {
    let mut cs = s.chars();
    matches!(
        (cs.next(), cs.next(), cs.next()),
        (Some(a), Some(b), None) if SURNAMES.contains(a) && "一二三七九".contains(b)
    ) && !NUMERAL_WORDS.contains(&s)
}

fn given_in_full_name(s: &str) -> bool {
    let given = match COMPOUND_SURNAMES.iter().find(|c| s.starts_with(*c)) {
        Some(c) if s.chars().count() == 4 => &s[c.len()..],
        _ => {
            let mut cs = s.chars();
            match (cs.next(), cs.clone().count()) {
                (Some(c), 2) if SURNAMES.contains(c) => cs.as_str(),
                _ => return false,
            }
        }
    };
    given
        .chars()
        .all(|c| !NEVER_IN_A_NAME.contains(c) || GIVEN_NAME_ONLY.contains(c))
}

/// Common translated-Japanese surname forms that legitimately begin with a
/// number. Numerals stay in [`NEVER_IN_A_NAME`] because admitting every
/// two-to-four-character phrase containing 一/三/九 floods the seed table with
/// quantities and chapter prose. This narrow escape hatch keeps names such as
/// 九条美姬、四宫辉夜 and 五十岚清 without weakening the general noise filter.
///
/// The downstream island, accessor-variety and acted-upon tests still have to
/// accept the candidate; a matching prefix is permission to be measured, not a
/// verdict that the phrase is a person.
const NUMERIC_SURNAME_PREFIXES: &[&str] = &[
    "一之濑",
    "一条",
    "一色",
    "二宫",
    "二阶堂",
    "三浦",
    "三上",
    "三宅",
    "四宫",
    "四月一日",
    "五十岚",
    "五月",
    "六道",
    "七海",
    "七濑",
    "八神",
    "八坂",
    "九条",
    "九十九",
    "十六夜",
];

fn allowed_numeric_name(name: &str) -> bool {
    let n = name.chars().count();
    (3..=6).contains(&n)
        && ![
            "太太", "母亲", "父亲", "妈妈", "爸爸", "同学", "老师", "小姐", "先生",
        ]
        .iter()
        .any(|role| name.ends_with(role))
        && NUMERIC_SURNAME_PREFIXES
            .iter()
            .any(|prefix| name.starts_with(prefix))
}

/// Words that pass every statistical test and are still not people: generic
/// person-nouns, narrative formulas, and bare role words. A book whose POV only
/// ever says 师父 does have such a character — but a role word names a slot,
/// not a person, and would weld different books' scenes together.
const NOT_A_NAME: &[&str] = &[
    // generic person-nouns. These refer to whoever is on stage — 剑来's narrator
    // calls both 陈平安 and 宋集薪 「少年」, both 陈平安 and 顾粲 「孩子」 — so they
    // name no one, yet 孩子 (207 mentions, density 6.1) sails past every
    // statistical test. A word that points at different people scene to scene is
    // definitionally not a name.
    "老者",
    "青年",
    "少年",
    "少女",
    "姑娘",
    "小姑娘",
    "小伙子",
    "小家伙",
    "丫头",
    "小子",
    "家伙",
    "老头",
    "老太",
    "老头子",
    "老太太",
    "老爷子",
    "汉子",
    "女侠",
    "大侠",
    "对方",
    "自己",
    "大家",
    "孩子",
    "男人",
    "女人",
    "妇人",
    "老人",
    "男子",
    "女子",
    "小孩",
    "男孩",
    "女孩",
    // what stands before a name, not a name: 名叫……的
    "名叫",
    // narrative formulas that stand before speech verbs
    "突然",
    "忽然",
    "果然",
    "居然",
    "竟然",
    "依然",
    "仍然",
    "显然",
    "既然",
    "自然",
    "当然",
    "猛然",
    "蓦然",
    "赫然",
    "悄然",
    "淡然",
    "漠然",
    "茫然",
    "愕然",
    "如果",
    "如今",
    "如此",
    "淡淡",
    "缓缓",
    "慢慢",
    "匆匆",
    "悄悄",
    "默默",
    "徐徐",
    "连连",
    "喃喃",
    "哈哈",
    "嘿嘿",
    "嘻嘻",
    "呵呵",
    "急忙",
    "连忙",
    "赶忙",
    "顿时",
    "随即",
    "然后",
    "然而",
    "不过",
    "旋即",
    "开口",
    "闻言",
    "点头",
    "摇头",
    "转头",
    "皱眉",
    "咬牙",
    "冷笑",
    "微笑",
    "大笑",
    "苦笑",
    "狂笑",
    "轻笑",
    "淡笑",
    "一笑",
    "点点头",
    "摇摇头",
    "笑眯眯",
    "此刻",
    "刚才",
    "今天",
    "明天",
    "昨天",
    "东西",
    "地方",
    "事情",
    "样子",
    "感觉",
    "目光",
    "眼神",
    "脸色",
    "表情",
    "语气",
    "身影",
    "身体",
    "脑海",
    "心头",
    "心底",
    // closed-class words: adverbs, modals, discourse markers, states. These
    // can pass every statistical test in a dialogue-heavy book (「放心，…」
    // fakes a left boundary), but no book uses them as a name — unlike
    // open-class nouns (白虎, 罐头), which do get to be characters and are
    // deliberately absent here.
    "可以",
    "应该",
    "必须",
    "至少",
    "放心",
    "确认",
    "直接",
    "简单",
    "好好",
    "已经",
    "立刻",
    "立即",
    "马上",
    "赶紧",
    "终于",
    "总算",
    "几乎",
    "大概",
    "也许",
    "或许",
    "可能",
    "恐怕",
    "似乎",
    "好像",
    "仿佛",
    "明明",
    "分明",
    "反正",
    "干脆",
    "索性",
    "毕竟",
    "难怪",
    "究竟",
    "到底",
    "无法",
    "明白",
    "清楚",
    "需要",
    "觉得",
    "认为",
    "希望",
    "打算",
    "准备",
    "决定",
    "开始",
    "结束",
    "发现",
    "想起",
    "记得",
    "忘记",
    "高兴",
    "生气",
    "愤怒",
    "激动",
    "紧张",
    "害怕",
    "恐惧",
    "惊讶",
    "吃惊",
    "震惊",
    "无奈",
    "尴尬",
    "犹豫",
    "沉默",
    "安静",
    "冷静",
    "平静",
    "认真",
    "仔细",
    "小心",
    "注意",
    "拜托",
    "谢谢",
    "多谢",
    "抱歉",
    "奇怪",
    "正常",
    "特别",
    "非常",
    "相当",
    "稍微",
    "顺便",
    "成功",
    "失败",
    "努力",
    "加油",
    "坚持",
    "其实",
    "确实",
    "总之",
    "另外",
    "后来",
    "从此",
    "慌忙",
    "急切",
    "焦急",
    "无语",
    "疑惑",
    "好奇",
    "郑重",
    "严肃",
    "温柔",
    "得意",
    "满意",
    "失望",
    "绝望",
    "兴奋",
    "咆哮",
    "牙疼",
    "等等",
    "尽管",
    "无论",
    "除非",
    "即便",
    "假如",
    "起码",
    "甚至",
    "何况",
    "反而",
    "老实",
    "眨眼",
    "转眼",
    // Book-scale offenders. On a 50-chapter probe these stay small, but across
    // all 1275 chapters of 剑来 they pile up into the top cast: 轻轻 4525×,
    // 依旧 3438×, 曾经 3146×, 双方 2781×, 左右 1979× (density 4.5 — above the
    // model-vetting gate!), 可惜 1634×. All closed-class, none ever a name.
    "轻轻",
    "依旧",
    "曾经",
    "双方",
    "左右",
    "可惜",
    // Narrative verbs and deictics that stand where a name stands (陈平安伸手道)
    // and so pass the speech-attribution anchor. Measured on 剑来 and 元尊, where
    // 伸手, 比如, 回头, 后者, 先前 all made the top-40 cast.
    "伸手",
    "比如",
    "回头",
    "后者",
    "前者",
    "先前",
    "以后",
    "以前",
    "后来者",
    "抬头",
    "低头",
    "转身",
    "起身",
    "上前",
    "开头",
    "半晌",
    "良久",
    "片刻",
    "这时",
    "那时",
    "一旁",
    "身后",
    "身前",
    "眼下",
    "自言自语",
    "不由自主",
    // role words and self-references
    "师父",
    "师尊",
    "师傅",
    "师兄",
    "师姐",
    "师妹",
    "师弟",
    "弟子",
    "徒弟",
    "哥哥",
    "姐姐",
    "妹妹",
    "弟弟",
    "爸爸",
    "妈妈",
    "爷爷",
    "奶奶",
    "叔叔",
    "阿姨",
    "舅舅",
    "老爸",
    "老妈",
    "老婆",
    "老公",
    "媳妇",
    "妻子",
    "房东",
    "渐渐",
    "旁边",
    "夫人",
    "公子",
    "小姐",
    "大人",
    "陛下",
    "殿下",
    "将军",
    "队长",
    "老板",
    "老师",
    "医生",
    "大夫",
    "护士",
    "警官",
    "前辈",
    "晚辈",
    "皇上",
    "皇帝",
    "太子",
    "公主",
    "属下",
    "卑职",
    "微臣",
    "老夫",
    "老子",
    "本座",
    "本王",
    "贫道",
    "本官",
    "本宫",
    // Places and stretches of prose that stand alone after a comma and get
    // acted upon (看向周围, 对整个) as often as a minor character does: 周围
    // sat in the top ten of five books, 整个 of four.
    "周围",
    "整个",
    "眼前",
    "远处",
    "头顶",
    "其身",
    "此事",
    "之类",
    "不用",
    "不管",
    "好不",
    "好不好",
    "大部分",
    "大部",
    "周边",
    "赶快",
    "尤其",
    "年长",
    "无限",
    "秋雨",
    // Common words, places and things that only surface once the cast above
    // them is taken off by hand: removing someone hands the seat to the next
    // in line, and these were what stood there across the corpus.
    "上次", "上边", "上面", "下午", "下巴", "下次", "下面", "不久", "不做", "不好意思", "不如", "不许", "不远处", "不通",
    "不错", "世上", "世间", "买方", "事实", "事实上", "交代", "享受", "今夜", "今日", "今晚", "以上", "价值", "价格", "伊朗",
    "低沉", "余下", "信封", "假设", "偏头", "偶尔", "全场", "全家", "全队", "公安", "公家", "关于", "其上", "其余", "军队",
    "冲击波", "冲走", "冶炼", "凭良心", "出售", "制造", "前世", "前些", "前台", "剩下", "包括", "匈奴", "区委", "卖方",
    "历史", "原先", "原告", "原始", "县委", "双手", "台下", "右边", "同样", "听说", "呓语", "呻吟", "喃喃自语", "喝完",
    "嘴角", "圆脸", "地面上", "场间", "块钱", "坦白地", "埋掉", "城内", "城墙", "城墙上", "夕阳", "外部", "外面", "夜晚",
    "夜风", "大多", "大拇指", "大约", "大自然", "大食", "天地间", "天空上", "天籁", "夹沙肉", "威力", "娃哈哈", "婚礼",
    "婴儿们", "子弹", "官府", "实践", "实际上", "实际性", "客观性", "宿命", "小腹", "巴比伦", "带回", "年代", "并且", "幸运",
    "开放", "弄得", "彼此", "往事", "德军", "德国", "心灵", "忽然开口", "思绪", "思考", "恋爱", "成群", "房租", "打死",
    "批评", "拉丁美洲", "拿起", "按照", "探究", "探讨", "接下", "推荐", "搬家", "收购", "放学", "敏捷", "教育", "文学",
    "无数", "旭日升", "旱獭", "昨夜", "晚上", "晚安", "普选", "朝廷", "本书", "本县", "杂志", "村巷", "柏林", "校园", "格斗",
    "桥上", "森林", "椅子", "楚国", "欧洲", "正好", "此女", "此物", "死死", "残忍", "残酷", "殿内", "比方", "民政", "汉军",
    "汽车", "沙鸡", "河水", "海风", "消费者", "消防", "温柔地", "火光", "火焰", "灰色", "燕国", "牙齿", "特效", "犬戎",
    "狠狠", "现场", "由此", "电梯门", "电车", "目下", "目前", "研发部", "硬度", "祝福", "神经", "神色", "空气", "突然地",
    "窗外", "等下", "等待", "简直", "管理", "类型", "繁华", "纽约", "结果", "绝不", "继续", "继而", "网络", "美国", "美眸",
    "老天", "老年", "老鼠", "而且", "而后", "耐力", "耳边", "联合国", "肉豆蔻", "苍穹上", "苍老", "苏州", "茅山术", "蒙古马",
    "街坊", "街道上", "西北欧", "西南", "警告", "计算机", "试炼", "该死", "谣言", "贵宾区", "走出", "赵军", "越南", "足以",
    "车子", "轰然", "辩护", "酒馆", "重新", "重重", "镜头", "长长", "门内", "阳光", "阻力", "隐藏", "雨水", "雨雹",
    "震荡波", "面带", "面无表情", "韩国", "风吹", "飘落", "饭后", "首先", "香气", "魏国", "鲜血", "黑布", "命运", "约公元",
    "玉米", "平方", "大萧条", "哇哇", "大多数", "张口", "脏话", "不行", "实际", "傍晚", "天空", "贪婪", "众多", "纪念",
    "灯光", "不成熟", "触动", "世界观", "伦理学", "地狱", "搅拌", "阳具", "神话",
];

/// Appellations worth carrying as relationship hints. The word itself is the
/// hint — mapping words to a closed label set is the model layer's job, and
/// keeping the raw word lets a human check the rules without one.
const APPELLATION: &[&str] = &[
    "师父",
    "师尊",
    "师傅",
    "恩师",
    "徒弟",
    "徒儿",
    "弟子",
    // 娘 and 妈 are absent on purpose: 骂娘, 老娘, 娘娘腔, 婆婆妈妈, 姑娘 bury the
    // handful of real uses, and they never voted anyway (see relation::word_label).
    "爹",
    "父亲",
    "母亲",
    "爸",
    "儿子",
    "女儿",
    "闺女",
    "爷爷",
    "奶奶",
    "外公",
    "外婆",
    "叔叔",
    "舅舅",
    "姑姑",
    "哥哥",
    "大哥",
    "二哥",
    "兄长",
    "老哥",
    "弟弟",
    "老弟",
    "姐姐",
    "妹妹",
    "兄弟",
    "姐妹",
    "堂兄",
    "表哥",
    "表妹",
    "夫人",
    "娘子",
    "相公",
    "丈夫",
    "妻子",
    "媳妇",
    "老婆",
    "老公",
    "夫君",
    "未婚妻",
    "未婚夫",
    "男朋友",
    "女朋友",
    "男友",
    "女友",
    "恋人",
    "师兄",
    "师弟",
    "师姐",
    "师妹",
    "师叔",
    "师伯",
    "同门",
    "同窗",
    "同学",
    "同事",
    "战友",
    "队友",
    "搭档",
    "朋友",
    "好友",
    "知己",
    "陛下",
    "殿下",
    "王爷",
    "主公",
    "主人",
    "大人",
    "属下",
    "部下",
    "卑职",
    "微臣",
    "少爷",
    "小姐",
    "老爷",
    "公子",
    "前辈",
    "晚辈",
    "长老",
    "掌门",
    "宗主",
    "队长",
    "组长",
    "老板",
    "上司",
    "老大",
    "仇人",
    "仇家",
    "死敌",
    "对手",
    "敌人",
];

/// Words that mark a sentence as *saying something about a bond*, used only to
/// rank which co-occurrence sentences are worth showing the model — not to label
/// anything. Recall over precision: a sentence with 道侣 or 抱住 reveals the
/// relationship; 「陈平安、宁姚、齐廷济五位剑修」 (a battle roster) reveals nothing,
/// yet both are equal co-occurrences. Uniform sampling drowns the first 40 spouse
/// markers under a thousand neutral co-locations, and the model then reads mostly
/// noise. Unlike [`APPELLATION`], these need not be *bound* to the pair — a loose
/// 道侣 in the sentence is still a strong hint the model can weigh. Kept to
/// unambiguous relationship words and specific two-body actions; generic verbs
/// (教, 救, 抱) are avoided because they fire on everything.
const RELATION_CUES: &[&str] = &[
    // romance / marriage
    "道侣",
    "媳妇",
    "夫妻",
    "夫君",
    "娘子",
    "相公",
    "恋人",
    "情郎",
    "心上人",
    "意中人",
    "未婚妻",
    "未婚夫",
    "成亲",
    "成婚",
    "完婚",
    "定情",
    "白头",
    "私奔",
    "倾心",
    "情意",
    "拥抱",
    "抱住",
    "搂住",
    "亲吻",
    "接吻",
    "牵手",
    "携手",
    "并肩",
    "脸红",
    "吃醋",
    "情郎",
    // master / disciple
    "师父",
    "师傅",
    "师尊",
    "恩师",
    "弟子",
    "徒弟",
    "徒儿",
    "亲传",
    "收徒",
    "拜师",
    "传授",
    "授业",
    "教导",
    "衣钵",
    "门下",
    "开山大弟子",
    // kin
    "父亲",
    "母亲",
    "娘亲",
    "亲娘",
    "亲爹",
    "儿子",
    "女儿",
    "闺女",
    "骨肉",
    "血脉",
    "亲生",
    "认亲",
    "爷爷",
    "奶奶",
    "外公",
    "外婆",
    // siblings / sworn
    "兄长",
    "大哥",
    "姐姐",
    "哥哥",
    "弟弟",
    "妹妹",
    "结拜",
    "义兄",
    "义弟",
    "手足",
    "兄妹",
    // friends
    "朋友",
    "好友",
    "知己",
    "挚友",
    "至交",
    "生死之交",
    "相依为命",
    "患难",
    "过命",
    // enmity
    "仇人",
    "死敌",
    "世仇",
    "血仇",
    "报仇",
    "杀父",
    "弑",
    "不共戴天",
    "你死我活",
    "宿敌",
    "仇敌",
    "深仇",
    "血海深仇",
    // specific two-body actions that carry a bond
    "背着",
    "背起",
    "抱起",
    "搀扶",
    "救下",
    "护住",
    "舍命",
    "磕头",
    "下跪",
];

/// Does this sentence carry any relationship signal? See [`RELATION_CUES`].
fn has_cue(sent: &str) -> bool {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    RE.get_or_init(|| {
        let pat = RELATION_CUES
            .iter()
            .map(|w| regex::escape(w))
            .collect::<Vec<_>>()
            .join("|");
        regex::Regex::new(&pat).unwrap()
    })
    .is_match(sent)
}

/// Words that mark a sentence as *saying who someone is* rather than merely
/// showing them doing something. Same job [`RELATION_CUES`] does for edges, and
/// the same doctrine: this only ranks which of a person's thousands of sentences
/// are worth handing to the model, and never labels anything.
///
/// A lead appears in nine thousand sentences and all but a few dozen are
/// 「陈平安点点头」. Uniform sampling hands the model forty nods; these words are
/// what pull the handful that carry an origin, a station, a look or a turn of
/// fate to the front. Generic copulas (是, 乃) are left out on purpose — a cue
/// that fires on every sentence ranks nothing.
const BACKGROUND_CUES: &[&str] = &[
    // origin and identity
    "出身",
    "身份",
    "来历",
    "本名",
    "名叫",
    "原名",
    "外号",
    "绰号",
    "人称",
    "自称",
    "祖上",
    "家世",
    "世家",
    "家族",
    "族人",
    "老家",
    "故乡",
    "遗孤",
    "孤儿",
    "血脉",
    "传人",
    // the past, told in passing
    "自幼",
    "从小",
    "当年",
    "早年",
    "昔日",
    "从前",
    "本是",
    "原是",
    "曾是",
    "曾经",
    "十年前",
    "年幼",
    "小时候",
    "生前",
    "长大",
    // station and rank
    "掌门",
    "宗主",
    "家主",
    "族长",
    "长老",
    "首座",
    "堂主",
    "门主",
    "城主",
    "帮主",
    "少主",
    "少爷",
    "小姐",
    "公子",
    "将军",
    "元帅",
    "皇帝",
    "太子",
    "王爷",
    "国主",
    "总管",
    "老板",
    "队长",
    "社长",
    "会长",
    "班长",
    "教授",
    "医生",
    "警官",
    "弟子",
    "亲传",
    "记名",
    "散修",
    "散人",
    // what they can do
    "天赋",
    "资质",
    "根骨",
    "天资",
    "修为",
    "境界",
    "突破",
    "剑术",
    "武功",
    "本事",
    "手段",
    "成名",
    "闻名",
    "名声",
    "名气",
    "威名",
    // what they are like
    "性子",
    "性格",
    "脾气",
    "为人",
    "生性",
    "向来",
    "从不",
    "最恨",
    "最爱",
    "心愿",
    "志向",
    "立志",
    "发誓",
    "执念",
    // what they look like
    "生得",
    "相貌",
    "容貌",
    "模样",
    "身形",
    "个子",
    "眉眼",
    "年纪",
    "岁上下",
    "少年",
    "少女",
    "青年",
    "老者",
    "妇人",
    "汉子",
    "书生",
    // turning points
    "死了",
    "战死",
    "身亡",
    "重伤",
    "废了",
    "拜师",
    "入门",
    "叛出",
    "逐出",
    "背叛",
    "失踪",
    "重生",
    "穿越",
];

/// Does this sentence say anything about who the person is? See [`BACKGROUND_CUES`].
fn has_background(sent: &str) -> bool {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    RE.get_or_init(|| {
        let pat = BACKGROUND_CUES
            .iter()
            .map(|w| regex::escape(w))
            .collect::<Vec<_>>()
            .join("|");
        regex::Regex::new(&pat).unwrap()
    })
    .is_match(sent)
}

fn has_clothing(sent: &str) -> bool {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    RE.get_or_init(|| {
        let pat = CLOTHING
            .iter()
            .map(|w| regex::escape(w))
            .collect::<Vec<_>>()
            .join("|");
        regex::Regex::new(&pat).unwrap()
    })
    .is_match(sent)
}

/// What someone has on is a scene, not a person: 「克莱恩身穿沾染着尘埃的灰蓝色
/// 工人制服」 is a disguise for one chapter, and a summary that reads it calls
/// him a worker. Worse, the clothes in a sentence are as often someone else's.
/// Such sentences are kept out of every background sample.
const CLOTHING: &[&str] = &[
    "穿着", "身穿", "身着", "穿上", "换上", "戴着", "头戴", "披着", "套着", "裹着", "一袭", "打扮",
];

/// Splits a sentence into the clauses a subject governs.
const CLAUSE_SEPS: &str = "，,：:；;…—";

/// Words that may stand before a clause's subject without making it anything
/// else: 「就算克莱恩……」「只见陈平安……」. Anything else there — 「搜查克莱恩家
/// 的警官」「示意克莱恩上去」 — makes the name an object or part of a modifier,
/// and the clause is about someone else.
const LEAD_WORDS: &[&str] = &[
    "而",
    "但",
    "但是",
    "可",
    "可是",
    "却",
    "只是",
    "不过",
    "于是",
    "随后",
    "然后",
    "接着",
    "此时",
    "这时",
    "那时",
    "当时",
    "此刻",
    "那就是",
    "就算",
    "即使",
    "即便",
    "虽然",
    "如果",
    "若是",
    "若",
    "要是",
    "当",
    "连",
    "就连",
    "唯有",
    "只有",
    "直到",
    "等到",
    "便",
    "又",
    "也",
    "还",
    "就",
    "才",
    "正",
    "都",
    "原来",
    "果然",
    "其实",
    "至于",
    "因为",
    "所以",
    "因此",
    "可惜",
    "幸好",
    "好在",
    "只见",
    "却见",
];

/// Joins subjects that share one predicate: 「高阳和王子凯一起……」.
const COORDINATORS: &[&str] = &["和", "与", "跟", "同", "及", "以及", "、", "还有"];

/// How one sentence stands to one person in it, for that person's background.
/// Ordered best first.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
enum Stance {
    /// The person is the clause's subject and the clause says who they are.
    Tells,
    /// The person is the clause's subject.
    Topic,
    /// The person is only mentioned: an object, or inside someone else's
    /// description. Used only to top up a sample that is otherwise too thin.
    Aside,
}

/// Is the person this clause opens on really its subject, given the text in
/// front of their name? A lead ending in 的 describes them (出身“值夜者”的克莱恩).
fn opens_on_subject(lead: &str) -> bool {
    let lead = lead.trim_matches(|c: char| c.is_whitespace() || "“”「」『』‘’\"'".contains(c));
    lead.is_empty() || lead.ends_with('的') || LEAD_WORDS.contains(&lead)
}

/// Each person's best [`Stance`] in one sentence. `hits` are the names found in
/// it, as (start, end, person) byte offsets into `sent`, in order.
fn stances(sent: &str, hits: &[(usize, usize, usize)]) -> HashMap<usize, Stance> {
    let mut out: HashMap<usize, Stance> = hits.iter().map(|h| (h.2, Stance::Aside)).collect();
    let mut cuts = vec![0];
    for (o, c) in sent.char_indices() {
        if CLAUSE_SEPS.contains(c) {
            cuts.push(o + c.len_utf8());
        }
    }
    cuts.push(sent.len());
    for w in cuts.windows(2) {
        let (c0, c1) = (w[0], w[1]);
        let mut tells: Option<bool> = None;
        let mut prev: Option<usize> = None;
        for &(s, e, pid) in hits.iter().filter(|h| h.0 >= c0 && h.0 < c1) {
            let subject = match prev {
                None => opens_on_subject(&sent[c0..s]),
                Some(pe) => COORDINATORS.contains(&sent[pe..s].trim()),
            };
            if !subject {
                break;
            }
            let is_tells = *tells.get_or_insert_with(|| has_background(&sent[c0..c1]));
            let st = if is_tells { Stance::Tells } else { Stance::Topic };
            let best = out.entry(pid).or_insert(st);
            *best = (*best).min(st);
            prev = Some(e);
        }
    }
    out
}

/// Where an appellation sits decides whether it says anything about *this* pair.
/// A sentence merely containing 爹 says nothing: 「李槐他爹」 is a third party and
/// 「杨家铺子的杨爷爷」 is a stranger — both of which used to label their pair 亲子.
/// Only three positions carry a bond, and everything else is dropped.
/// `crowd` is how many of the cast share this sentence — direct address only
/// speaks about a pair when the pair is alone in it.
/// `pair` holds each member's name and aliases.
fn bound_hints(
    sent: &str,
    present: &[&'static str],
    pair: [&[&str]; 2],
    crowd: usize,
) -> Vec<&'static str> {
    present
        .iter()
        .copied()
        .filter(|w| {
            sent.match_indices(w)
                .any(|(s, _)| bound_here(sent, s, w, pair, crowd))
        })
        .collect()
}

fn bound_here(sent: &str, s: usize, w: &str, pair: [&[&str]; 2], crowd: usize) -> bool {
    // A possessive hands the appellation to whoever owns it — 崔瀺的爷爷 is the
    // grandfather, not 崔瀺 — and Chinese drops the 的 freely (宁姚爹娘), so a
    // name sitting immediately to the left is a possessive too, not an
    // apposition. Either way it only speaks about the pair when a copula makes
    // the other member that person: 郑大风是杨老头的嫡传弟子.
    if possessive_before(sent, s).is_some()
        || pair.iter().flat_map(|m| m.iter()).any(|n| sent[..s].ends_with(n))
    {
        return copula_rescue(sent, s, pair);
    }
    // Apposition (大徒弟刘羡阳) is deliberately not accepted. It does establish
    // that 刘羡阳 is a 徒弟 — but of 老姚, who is not in the pair. A role word
    // tells you what one person is; only the two positions below tell you what
    // the two are *to each other*.
    //
    // Direct address — 「师父，……」 — with nobody else in the sentence to be
    // talking to.
    if crowd != 2 {
        return false;
    }
    let e = s + w.len();
    let opens = sent[..s]
        .chars()
        .next_back()
        .is_none_or(|c| "「“\"'，,：:（(".contains(c));
    let closes = sent[e..]
        .chars()
        .next()
        .is_none_or(|c| "」”\"'，,！!？?。.、".contains(c));
    if !(opens && closes) {
        return false;
    }
    // Whoever is named *inside* the speech is being talked about, not talked to.
    // 剑来 ch.171 — 李槐 says 「爹，…以前跟陈平安在一起的时候…」: he is addressing
    // his own father, who is not in the cast at all, while 陈平安 is merely
    // mentioned. Read as address, that labelled the two of them 亲子.
    match sent[..s].rfind(['「', '“', '"']) {
        Some(q) => !pair.iter().flat_map(|m| m.iter()).any(|n| sent[q..].contains(n)),
        None => true,
    }
}

/// The 的/他/她 that hands an appellation to an owner, if one stands just before
/// it. Modifiers may intervene (杨老头的嫡传弟子), punctuation may not.
fn possessive_before(sent: &str, s: usize) -> Option<usize> {
    for (i, c) in sent[..s].char_indices().rev().take(4) {
        if "，,。！？「」“”".contains(c) {
            return None;
        }
        if "的他她其".contains(c) {
            return Some(i);
        }
    }
    None
}

/// Words that may stand between a subject and its 是 without changing what the
/// 是 says (裴钱终究是, 陈平安毕竟是). Negations stay out — 宋集薪从来不是我的朋友
/// denies the bond — and so does every verb: in 张述桐知道是…路青怜父亲 the 是
/// belongs to what he knows, not to him.
const COPULA_ADVERBS: &[&str] = &[
    "终究", "毕竟", "其实", "确实", "的确", "本来", "本身", "原本", "原来", "果然", "竟然",
    "居然", "当然", "自然", "已经", "早就", "早已", "依然", "仍然", "显然", "明显", "分明",
    "好像", "似乎", "大概", "可能", "肯定", "一定", "必然", "好歹", "总归", "应该", "也", "又",
    "就", "便", "才", "正", "都", "还", "倒", "却", "可", "真", "仍", "本", "算", "乃", "会",
    "能",
];

/// Does `text` end with one of `names`, bare or under a courtesy title or a
/// nickname suffix (郗菁大人, 红鸾姐)? Either way it is that person.
fn ends_with_name(text: &str, names: &[&str]) -> bool {
    let bare = |t: &str| names.iter().any(|n| t.ends_with(n));
    bare(text)
        || TITLES
            .iter()
            .chain(KIN_SUFFIXES)
            .any(|s| text.strip_suffix(s).is_some_and(bare))
}

/// Pronouns that may own the appellation in place of the other member's name:
/// 高阳是他最好的朋友 said of 王子凯, 陈平安其实是我的小师叔 said by 李槐.
/// Plurals (他们) own it jointly with people outside the pair.
const COPULA_PRONOUNS: &[&str] = &["自己", "他", "她", "我", "你"];

/// How much may sit between the owner and the appellation: 的 plus modifiers,
/// as in 他最好的也是唯一的朋友.
const OWNER_TAIL: usize = 8;

/// `<one member>是<the other>的<appellation>` — the copula makes the possessive
/// a statement about the pair after all: 郑大风是杨老头的嫡传弟子. `s` is where
/// the appellation starts.
///
/// Each part is checked, because a 是 anywhere in the clause used to do: 冬日
/// 重现 labelled both heroines 亲子 off 路青怜是怎么说服了她的奶奶 and 张述桐
/// 知道是…路青怜父亲. So, inside the clause:
///   · right before the 是, give or take an adverb, stands one member;
///   · right after it stands the owner — the other member by name (你李槐 is
///     still 李槐), or a pronoun standing for them — not 圈子 or 龙泉剑宗;
///   · from the owner to the appellation there is only a short 的 phrase.
///
/// A pronoun is taken on trust. It is right far more often than not (高阳是他
/// 最好的朋友, 陈平安其实是我的小师叔); the miss it lets through is 路青怜是他的
/// 亲生女儿, where 他 is her father — one hint, which [`relation::from_hints`]
/// will not label on alone.
fn copula_rescue(sent: &str, s: usize, pair: [&[&str]; 2]) -> bool {
    let head = &sent[..s];
    let clause = match head.rfind(|c: char| "，,。！？!?：:；;「」“”\"、—".contains(c)) {
        Some(i) => &head[i + head[i..].chars().next().map_or(0, char::len_utf8)..],
        None => head,
    };
    clause.match_indices('是').any(|(i, _)| {
        let after = &clause[i + '是'.len_utf8()..];
        let Some((owner, rest)) = owner_after(after, pair) else {
            return false;
        };
        let tail = rest.chars().count();
        if tail > OWNER_TAIL || (tail > 0 && !rest.contains('的')) {
            return false;
        }
        // A named owner needs the other member as subject; a pronoun owner
        // needs either one, and stands for the other.
        let is_subject = |sub: &str| match owner {
            Some(m) => ends_with_name(sub, pair[1 - m]),
            None => pair.iter().any(|names| ends_with_name(sub, names)),
        };
        // Peel adverbs one at a time, checking for the name first so one
        // ending in an adverb's character (李正) is not eaten.
        let mut subject = &clause[..i];
        loop {
            if is_subject(subject) {
                return true;
            }
            match COPULA_ADVERBS.iter().find(|a| subject.ends_with(*a)) {
                Some(a) => subject = &subject[..subject.len() - a.len()],
                None => return false,
            }
        }
    })
}

/// The owner standing right after a 是: `Some(member)` for a name (optionally
/// introduced by 你/我), `None` for a pronoun; and what follows it.
fn owner_after<'a>(after: &'a str, pair: [&[&str]; 2]) -> Option<(Option<usize>, &'a str)> {
    let named = |t: &'a str| {
        (0..2)
            .flat_map(|m| pair[m].iter().map(move |n| (m, *n)))
            .filter(|(_, n)| t.starts_with(n))
            .max_by_key(|(_, n)| n.len())
            .map(|(m, n)| (Some(m), &t[n.len()..]))
    };
    if let Some(hit) = named(after) {
        return Some(hit);
    }
    // 是你陈平安的, 是小师弟陈平安的: a pronoun or a title set before the name.
    for p in ["你", "我"] {
        if let Some(hit) = after.strip_prefix(p).and_then(named) {
            return Some(hit);
        }
    }
    let titled = after.strip_prefix(['小', '大']).unwrap_or(after);
    if let Some(hit) = APPELLATION
        .iter()
        .find_map(|t| titled.strip_prefix(t))
        .and_then(named)
    {
        return Some(hit);
    }
    let p = COPULA_PRONOUNS.iter().find(|p| after.starts_with(*p))?;
    let rest = &after[p.len()..];
    (!rest.starts_with('们')).then_some((None, rest))
}

/// The raw candidate table, for probes: (candidate, count, anchored, boundary).
/// Tuning the filters against a real book requires seeing what they saw.
pub fn candidate_stats(
    text: &str,
    chapters: &[Chapter],
    upto: usize,
) -> Vec<(String, u32, u32, u32, u32)> {
    let n = upto.min(chapters.len());
    let mut paras: Vec<(usize, &str)> = Vec::new();
    for ch in chapters.iter().take(n) {
        for line in text[ch.body_start..ch.span.end].split('\n') {
            let line = line.trim();
            if !line.is_empty() {
                paras.push((ch.index, line));
            }
        }
    }
    candidates(&paras)
        .into_iter()
        .map(|(name, st)| (name, st.count, st.anchored, st.boundary, st.boundary_r))
        .collect()
}

pub fn scan(text: &str, chapters: &[Chapter], upto: usize) -> Cast {
    scan_without(text, chapters, upto, &[])
}

/// [`scan`], with names the reader took off this book's graph left out of it
/// as if they were not names at all: the seats are filled by the same rules
/// from whoever is left.
pub fn scan_without(text: &str, chapters: &[Chapter], upto: usize, removed: &[String]) -> Cast {
    scan_with_overrides(text, chapters, upto, removed, &[])
}

/// [`scan`], applying both reader-removed names and reader-added names.
/// Manually added names are injected into the graph pass so they receive real
/// mention counts, timelines, evidence sentences and co-occurrence edges, and
/// are always kept through pruning.
pub fn scan_with_overrides(
    text: &str,
    chapters: &[Chapter],
    upto: usize,
    removed: &[String],
    added: &[String],
) -> Cast {
    let n = upto.min(chapters.len());
    let mut paras: Vec<(usize, &str)> = Vec::new();
    for ch in chapters.iter().take(n) {
        for line in text[ch.body_start..ch.span.end].split('\n') {
            let line = line.trim();
            if !line.is_empty() {
                paras.push((ch.index, line));
            }
        }
    }
    let cands = candidates(&paras);
    let mut members = select(&cands, &paras);
    for name in added {
        let name = name.trim();
        if name.is_empty() || removed.iter().any(|r| r == name) {
            continue;
        }
        let already = members
            .iter()
            .any(|m| m.name == name || m.aliases.iter().any(|a| a == name));
        if already {
            continue;
        }
        let mentions: u32 = paras
            .iter()
            .map(|(_, line)| line.matches(name).count() as u32)
            .sum();
        if mentions > 0 {
            members.push(Member {
                name: name.to_string(),
                aliases: Vec::new(),
                mentions,
            });
        }
    }
    let (people, edges, n_chapters) = graph(&paras, members);
    let romance_focus = crate::focus::analyze(text, &chapters[..n]).romance.zh();
    let relationship = crate::romance::analyze(&paras, &people, &edges, n_chapters, romance_focus);
    let ranked = people.iter().map(|p| (p.name.clone(), p.aliases.clone())).collect();
    let mut cast = prune(people, edges, n_chapters, removed, added);
    cast.relationship = Some(relationship);
    cast.ranked = ranked;
    cast
}

/// Diagnostic: the full ranked cast *before* [`prune`] trims it to [`TOP_CAST`],
/// so a probe can see where a missed lead fell — its count, chapters, density,
/// and debut — instead of just vanishing from the pruned graph.
pub fn scan_ranked(text: &str, chapters: &[Chapter], upto: usize) -> Vec<Person> {
    let n = upto.min(chapters.len());
    let mut paras: Vec<(usize, &str)> = Vec::new();
    for ch in chapters.iter().take(n) {
        for line in text[ch.body_start..ch.span.end].split('\n') {
            let line = line.trim();
            if !line.is_empty() {
                paras.push((ch.index, line));
            }
        }
    }
    let cands = candidates(&paras);
    let members = select(&cands, &paras);
    graph(&paras, members).0
}

#[derive(Default)]
struct Stat {
    count: u32,
    left: HashSet<char>,
    right: HashSet<char>,
    /// Times this stood before a speech verb with a clean left boundary
    /// (「」吕树说道). Diagnostics only: it looked like the strongest signal,
    /// but subject-omitted formulas (继续道：) anchor more than most names do.
    anchored: u32,
    /// Occurrences whose left neighbour is not a CJK char. A name is a
    /// referential island: it follows punctuation, quotes, or a paragraph
    /// start. A common word is glued into prose (一口气, 的同学, 就可以) —
    /// frequency and accessor variety cannot tell those from names; this can.
    boundary: u32,
    /// Same, for the right neighbour. An utterance-opening word (「放心，…)
    /// fakes the left boundary in dialogue-heavy books; both at once is what
    /// only a vocative or a bare subject — a name — manages regularly.
    boundary_r: u32,
    /// Occurrences standing right after an [`OBJECT_CUE`] — 和许不令、找张翔.
    /// The island test asks whether a candidate stands alone; this asks whether
    /// anyone ever does anything *to* it, which is what a gesture word standing
    /// alone after a comma (，抬手道：) cannot fake.
    object: u32,
}

/// Seed name candidates from dialogue attribution, then count each across the
/// whole range together with its neighbour characters.
fn candidates(paras: &[(usize, &str)]) -> Vec<(String, Stat)> {
    let mut seeds: HashSet<String> = HashSet::new();
    let mut anchored: HashMap<String, u32> = HashMap::new();
    let mut idx: Vec<(usize, char)> = Vec::with_capacity(256);
    for &(_, line) in paras {
        idx.clear();
        idx.extend(line.char_indices());
        let n = idx.len();
        for i in 0..n {
            let ci = idx[i].1;
            if SPEECH.contains(&ci) {
                // Anchor at the end of the verb cluster (the 道 of 说道), with
                // punctuation or end-of-line after it.
                let next = idx.get(i + 1).map(|x| x.1);
                if !next.is_some_and(|c| SPEECH.contains(&c)) && after_ok(next) {
                    let mut j = i;
                    while j > 0 && SPEECH.contains(&idx[j - 1].1) {
                        j -= 1;
                    }
                    if j == 0 || !false_friend(idx[j - 1].1, idx[j].1) {
                        let mut k = j;
                        while k > 0
                            && j - k < 6
                            && is_cjk(idx[k - 1].1)
                            && !SPEECH.contains(&idx[k - 1].1)
                        {
                            k -= 1;
                        }
                        let end_b = idx[j].0;
                        // Every suffix of the run is a candidate: the run may open with
                        // narrative (这时吕树) — statistics keep the name and drop the rest.
                        for l in 2..=(j - k).min(4) {
                            let s = &line[idx[j - l].0..end_b];
                            if !seeds.contains(s) {
                                seeds.insert(s.to_string());
                            }
                        }
                        // A whole run with punctuation on its left is a clean anchor: the
                        // speaker and nothing else stands before the verb.
                        if (2..=4).contains(&(j - k)) && (k == 0 || !is_cjk(idx[k - 1].1)) {
                            let s = &line[idx[k].0..end_b];
                            if let Some(c) = anchored.get_mut(s) {
                                *c += 1;
                            } else {
                                anchored.insert(s.to_string(), 1);
                            }
                        }
                    }
                }
            }
            // Second seed source: whoever stands right after an interaction word
            // (和宁玉合、找陈思凝).
            if OBJECT_CUE.contains(&ci) {
                let mut e = i + 1;
                while e < n && e - i <= 3 && is_cjk(idx[e].1) {
                    e += 1;
                }
                if e > i + 2 {
                    let start_b = idx[i + 1].0;
                    for l in 2..=(e - i - 1).min(3) {
                        let end_b = if i + 1 + l == n {
                            line.len()
                        } else {
                            idx[i + 1 + l].0
                        };
                        let s = &line[start_b..end_b];
                        if !seeds.contains(s) {
                            seeds.insert(s.to_string());
                        }
                    }
                }
            }
        }
    }
    seeds.retain(|s| {
        (!s.chars().any(|c| NEVER_IN_A_NAME.contains(c))
            || allowed_numeric_name(s)
            || middle_in_full_name(s)
            || given_in_full_name(s)
            || numeral_given_name(s))
            && !NOT_A_NAME.contains(&s.as_str())
    });

    let mut names: Vec<String> = seeds.into_iter().collect();
    names.sort();
    let mut stats: Vec<Stat> = names
        .iter()
        .map(|n| Stat {
            anchored: anchored.get(n).copied().unwrap_or(0),
            ..Stat::default()
        })
        .collect();
    // Index by first 2 chars using fast u32 hashing + 8KB L1 head bitmap.
    #[derive(Default)]
    struct FastU32Hasher(u64);
    impl std::hash::Hasher for FastU32Hasher {
        #[inline]
        fn finish(&self) -> u64 {
            self.0
        }
        #[inline]
        fn write(&mut self, bytes: &[u8]) {
            for &b in bytes {
                self.0 = (self.0.rotate_left(5) ^ (b as u64)).wrapping_mul(0x517cc1b727220a95);
            }
        }
        #[inline]
        fn write_u32(&mut self, i: u32) {
            self.0 = (i as u64).wrapping_mul(0x517cc1b727220a95);
        }
    }
    let mut head_bmp = [0u64; 1024];
    let mut by_pair: HashMap<u32, Vec<usize>, std::hash::BuildHasherDefault<FastU32Hasher>> =
        HashMap::default();
    for (i, name) in names.iter().enumerate() {
        let mut it = name.chars();
        if let (Some(c0), Some(c1)) = (it.next(), it.next()) {
            let u = c0 as u32;
            if u < 65536 {
                head_bmp[(u >> 6) as usize] |= 1u64 << (u & 63);
            }
            let key = ((c0 as u32) << 16) | (c1 as u32 & 0xffff);
            by_pair.entry(key).or_default().push(i);
        }
    }
    for &(_, line) in paras {
        idx.clear();
        idx.extend(line.char_indices());
        let n = idx.len();
        if n < 2 {
            continue;
        }
        let mut prev = '\n';
        for pos in 0..(n - 1) {
            let (o, c0) = idx[pos];
            let u = c0 as u32;
            if u < 65536 && (head_bmp[(u >> 6) as usize] & (1u64 << (u & 63))) != 0 {
                let key = (u << 16) | (idx[pos + 1].1 as u32 & 0xffff);
                if let Some(ids) = by_pair.get(&key) {
                    let tail = &line[o..];
                    for &i in ids {
                        let name = &names[i];
                        if tail.starts_with(name.as_str()) {
                            let st = &mut stats[i];
                            st.count += 1;
                            if !is_cjk(prev) {
                                st.boundary += 1;
                            }
                            if OBJECT_CUE.contains(&prev) {
                                st.object += 1;
                            }
                            if st.left.len() < 4 {
                                st.left.insert(prev);
                            }
                            let right = tail[name.len()..].chars().next().unwrap_or('\n');
                            if !is_cjk(right) {
                                st.boundary_r += 1;
                            }
                            if st.right.len() < 4 {
                                st.right.insert(right);
                            }
                        }
                    }
                }
            }
            prev = c0;
        }
    }
    names.into_iter().zip(stats).collect()
}

struct Member {
    name: String,
    aliases: Vec<String>,
    mentions: u32,
}

fn island(st: &Stat, standalone: u32) -> bool {
    st.boundary * 5 >= standalone * 2
}

/// How much of each frequent candidate's ink is really a longer candidate's
/// (如雪 inside 苏如雪). Those occurrences never touch a boundary — the surname
/// is glued to their left — so the island test must not count them. Only a
/// full-name-shaped island may claim ink: otherwise any frequent fragment
/// (想继续, 请继续) quietly rescues the common word it ends with.
fn overlaps(cands: &[(String, Stat)], frequent: &[usize]) -> Vec<u32> {
    frequent
        .iter()
        .map(|&i| {
            frequent
                .iter()
                .filter(|&&j| {
                    j != i
                        // Both ends: the speech harvest only ever produced
                        // suffixes (如雪 out of 苏如雪), but a cue harvest cuts
                        // names short too (许不 out of 和许不令), and a fragment
                        // must be judged on its standalone ink either way.
                        && (cands[j].0.ends_with(cands[i].0.as_str())
                            || cands[j].0.starts_with(cands[i].0.as_str()))
                        && full_name_shaped(&cands[j].0)
                        && island(&cands[j].1, cands[j].1.count)
                })
                .map(|&j| cands[j].1.count)
                .max()
                .unwrap_or(0)
        })
        .collect()
}

/// The tests [`select`] puts one frequent candidate through, kept apart so a
/// probe can see which one decided — see [`verdicts`].
struct Verdict {
    standalone: u32,
    variety: bool,
    island: bool,
    acted_upon: bool,
}

impl Verdict {
    fn alive(&self) -> bool {
        self.variety && self.island && self.acted_upon
    }
}

fn verdict(name: &str, st: &Stat, over: u32) -> Verdict {
    // Accessor variety: a name is met in varied company on both sides; a
    // crossing fragment (树笑) is stuck to the same neighbour forever.
    let need = if st.count >= 15 { 3 } else { 2 };
    // Frequency and accessor variety admit any common word; what they
    // cannot fake is being a referential island: standing against
    // punctuation, a quote, or a paragraph start instead of glued into
    // prose (一口气, 的同学, 就可以). Measured on 大王饶命 and
    // 异兽迷城: real names 42–77%, common words at most 37% — even
    // 继续, which anchors 继续道： constantly, stays at 35%.
    let standalone = st.count.saturating_sub(over);
    // A frequent word nobody ever acts upon is a gesture, not a person.
    // Judged on standalone ink only: a given name living inside a full
    // name (静春 in 齐静春, 烈阳 in 风烈阳) is rarely addressed alone, and
    // killing it here would cost the full name its alias.
    // Seeding from the cue means junk arrives pre-supplied with a few
    // hits (对整个, 和真正), so the bar is a rate, not a single hit —
    // and both halves must hold. Being acted upon says a person is
    // meant; ending a clause says a whole referent is meant, not the
    // head of a phrase. Junk fails one or the other every time (年轻
    // 受事 5% but 右边界 1%; 今日 右边界 26% but 受事 1%), while every
    // real name in the corpus clears 受事 ≥ 2.6% and 右边界 ≥ 3%.
    // A lead told almost only as a sentence subject ends a clause too rarely
    // for the right-edge half: 绍宋's 赵玖 (4975 mentions) is 赵玖微微点头 and
    // 赵玖沉默片刻, while dialogue calls him 官家 — 右边界 2.0%. A surname-led
    // two-character name standing after punctuation three times in five
    // (赵玖 76%, where junk tops out at 37%) and acted upon at the usual rate
    // is a person whichever way the clause ends. Rarely is not never: the
    // head of longer names (玄鉴仙族's 李玄, 李渊) passes all of that and ends a
    // clause 0.0% of the time. And a name is whole on its own: 医道官途's 张大
    // stands alone 1% of the time (张大官人), 宝鉴's 秦老 50% (秦老爷子), while
    // every lead this lets in does 84% or more (赵玖 98%, 狼图腾's 陈阵 93%).
    let subject = {
        let mut cs = name.chars();
        cs.next().is_some_and(|c| SURNAMES.contains(c))
            && cs.next().is_some()
            && cs.next().is_none()
            && standalone * 3 >= st.count * 2
            && st.boundary * 5 >= standalone * 3
            && st.object * 50 >= standalone
            && st.boundary_r * 100 >= standalone
    };
    let acted_upon = standalone < OBJECT_FLOOR
        || (st.object * 50 >= standalone && (st.boundary_r * 33 >= standalone || subject));
    // A full three-character name in a book told like a chronicle: 绍宋 writes
    // 而韩世忠 and 是韩世忠 as often as ，韩世忠, and its third lead (1674
    // mentions) stood after punctuation 39.7% of the time against the 40% bar.
    // A surname-led three-character string that also ends a clause and is acted
    // upon at a name's rate is that name.
    let full_name = name.chars().count() == 3
        && full_name_shaped(name)
        // 董小姐, 彭师傅: a surname and a title, which the title folds handle.
        && !TITLES.iter().chain(ROLE_TAILS).chain(&["小姐"]).any(|t| name.ends_with(t))
        && st.boundary * 20 >= standalone * 7
        && st.boundary_r * 10 >= standalone
        && st.object * 25 >= standalone;
    // A heroine told by a first-person narrator is 我和米彩, 对米彩说, 给米彩:
    // 我的26岁女房客's 米彩 (8360 mentions) stands after punctuation 37% of
    // the time, under the bar, because a fifth of her ink follows a word that
    // acts upon her. Behind such a word a name is just as whole a referent as
    // behind a comma, so it counts half — and only for a candidate that already
    // stands alone often and ends a clause like a name: junk seeded off the
    // cue (对整个, 和真正) never stands after punctuation at all. And it has to
    // be acted upon like a person, not a place or a time: 前世, 上面, 夜色 come
    // after such a word 3–4% of the time, 智子, 苦荷 7%, 婉儿, 秦萱冰 13–18%.
    let acted_island = st.boundary * 10 >= standalone * 3
        && st.object * 50 >= standalone * 3
        && (st.boundary * 2 + st.object) * 5 >= standalone * 4
        && st.boundary_r * 20 >= standalone;
    Verdict {
        standalone,
        variety: st.count >= MIN_MENTIONS && st.left.len() >= need && st.right.len() >= need,
        island: island(st, standalone)
            || strong_two_char_name(name, st, standalone)
            || full_name
            || acted_island,
        acted_upon,
    }
}

/// Does `host` ever speak of themselves as `alias`? A quoted line that says
/// 老宋 not as a vocative (“老宋，……” is someone talking *to* him), spoken by
/// the host: their name right after the closing quote (“……”宋南山浓眉一竖) or
/// leading into it (胡不归道：“我老胡……”).
fn speaks_as(paras: &[(usize, &str)], alias: &str, host: &str) -> bool {
    paras.iter().any(|&(_, line)| {
        let mut rest = line;
        while let Some(open) = rest.find('“') {
            let before = &rest[..open];
            let body_start = open + '“'.len_utf8();
            let Some(len) = rest[body_start..].find('”') else {
                break;
            };
            let quote = &rest[body_start..body_start + len];
            let after = &rest[body_start + len + '”'.len_utf8()..];
            let named = quote.match_indices(alias).any(|(i, _)| {
                let prev = quote[..i].chars().next_back();
                let next = quote[i + alias.len()..].chars().next();
                let opens_clause = prev.map_or(true, |c| "，。！？…".contains(c));
                !(opens_clause && next.is_some_and(|c| "，,！!".contains(c)))
            });
            let lead = before.char_indices().rev().nth(19).map_or(before, |(i, _)| &before[i..]);
            let by_host = after.starts_with(host)
                || (lead.contains(host) && lead.ends_with(|c| "：:，,".contains(c)));
            if named && by_host {
                return true;
            }
            rest = after;
        }
        false
    })
}

/// A full name the acted-upon test killed although one of its own fragments
/// survived on ink this name lent it. 冬日重现's lead 张述桐 (18749 mentions)
/// is nearly always a sentence subject — 张述桐想、张述桐看 — so it ends a
/// clause 1.7% of the time and fails the right-edge half; meanwhile 张述 and
/// 述桐 passed on the standalone remainder and split him into two people. The
/// same shape killed 宋南山 (南山 lived) and 玄鉴仙族's 李渊平 (渊平 lived).
///
/// What separates these from the 名+动词 junk that test exists to stop (吕树看,
/// 陈歌不, 周元感 — measured across the corpus, it is most of what it kills) is
/// whose ink the fragment is. 张述桐 accounts for 100% of 张述 and 96% of 述桐;
/// 陈歌看 accounts for 3% of 陈歌. A fragment that almost never appears outside
/// one longer name is that name — the rule [`select`] already applies when
/// folding 许不 into 许不令 — so the longer name, not the fragment, is the unit.
/// The fragment must still pass every test on its own standalone ink, and the
/// host must still pass variety and island on its full count.
fn welded_host(cands: &[(String, Stat)], i: usize, v: &Verdict, survived: &[usize]) -> bool {
    let (name, st) = &cands[i];
    v.variety
        && v.island
        && !v.acted_upon
        && full_name_shaped(name)
        && survived.iter().any(|&s| {
            let frag = cands[s].0.as_str();
            s != i
                && frag.chars().count() >= 2
                && frag.chars().count() < name.chars().count()
                && (name.starts_with(frag) || name.ends_with(frag))
                && st.count * 4 >= cands[s].1.count * 3
        })
}

/// Diagnostic: every frequent candidate with the raw counts and the verdict of
/// each test in [`select`], so a threshold change can be judged across a
/// corpus by who it kills and who it saves, not by one book.
pub struct VerdictRow {
    pub name: String,
    pub count: u32,
    pub standalone: u32,
    pub boundary: u32,
    pub boundary_r: u32,
    pub object: u32,
    pub full_name_shaped: bool,
    pub variety: bool,
    pub island: bool,
    pub acted_upon: bool,
}

pub fn verdicts(text: &str, chapters: &[Chapter], upto: usize) -> Vec<VerdictRow> {
    let n = upto.min(chapters.len());
    let mut paras: Vec<(usize, &str)> = Vec::new();
    for ch in chapters.iter().take(n) {
        for line in text[ch.body_start..ch.span.end].split('\n') {
            let line = line.trim();
            if !line.is_empty() {
                paras.push((ch.index, line));
            }
        }
    }
    let cands = candidates(&paras);
    let frequent: Vec<usize> = (0..cands.len())
        .filter(|&i| cands[i].1.count >= MIN_MENTIONS)
        .collect();
    let overlap = overlaps(&cands, &frequent);
    frequent
        .iter()
        .zip(&overlap)
        .map(|(&i, &over)| {
            let (name, st) = &cands[i];
            let v = verdict(name, st, over);
            VerdictRow {
                name: name.clone(),
                count: st.count,
                standalone: v.standalone,
                boundary: st.boundary,
                boundary_r: st.boundary_r,
                object: st.object,
                full_name_shaped: full_name_shaped(name),
                variety: v.variety,
                island: v.island,
                acted_upon: v.acted_upon,
            }
        })
        .collect()
}

fn select(cands: &[(String, Stat)], paras: &[(usize, &str)]) -> Vec<Member> {
    let frequent: Vec<usize> = (0..cands.len())
        .filter(|&i| cands[i].1.count >= MIN_MENTIONS)
        .collect();
    let overlap = overlaps(cands, &frequent);
    let verdicts: Vec<Verdict> = frequent
        .iter()
        .zip(&overlap)
        .map(|(&i, &over)| verdict(&cands[i].0, &cands[i].1, over))
        .collect();
    let survived: Vec<usize> = frequent
        .iter()
        .zip(&verdicts)
        .filter(|(_, v)| v.alive())
        .map(|(&i, _)| i)
        .collect();
    let alive: Vec<usize> = frequent
        .iter()
        .zip(&verdicts)
        .filter(|&(&i, v)| v.alive() || welded_host(cands, i, v, &survived))
        .map(|(&i, _)| i)
        .collect();
    // 吕树笑 out of 吕树笑道: an extension far rarer than the name it extends
    // is an adverb stuck to it, not a longer name.
    let alive: Vec<usize> = alive
        .iter()
        .copied()
        .filter(|&b| {
            !alive.iter().any(|&a| {
                a != b
                    && cands[b].0.contains(cands[a].0.as_str())
                    && cands[b].1.count < cands[a].1.count / 8
            })
        })
        .collect();

    // 张扬道 out of 张扬道：, 村长说 out of 对村长说: a speaker and the verb
    // that attributes the line, frequent enough to beat the 1/8 bar above
    // when the speaker talks a lot. No name ends in 说; one ending in 道 or 问
    // is only dropped when the name before it is a person met twice as often
    // without it — 叶无 is all 叶无道, and 叶无道 is the name.
    let alive: Vec<usize> = alive
        .iter()
        .copied()
        .filter(|&b| {
            let name = cands[b].0.as_str();
            if name.chars().count() < 3 {
                return true;
            }
            let Some(last) = name.chars().next_back() else {
                return true;
            };
            let stem = &name[..name.len() - last.len_utf8()];
            match last {
                '说' | '讲' => false,
                '道' | '问' => !alive
                    .iter()
                    .any(|&a| cands[a].0 == stem && cands[a].1.count >= cands[b].1.count * 2),
                _ => true,
            }
        })
        .collect();

    // Fold a bare given name into its full name when exactly one claims it.
    let full_of = |g: &str| -> Option<usize> {
        let mut it = alive
            .iter()
            .copied()
            .filter(|&f| cands[f].0.ends_with(g) && full_name_shaped(&cands[f].0));
        match (it.next(), it.next()) {
            (Some(f), None) => Some(f),
            _ => None,
        }
    };
    let mut folded: HashMap<usize, Vec<usize>> = HashMap::new();
    let mut taken: HashSet<usize> = HashSet::new();
    // The mirror case: a fragment cut off the *front* of a name (许不 out of
    // 许不令, 渡边 out of 渡边彻, 小野 out of 小野美月/美花). The island test
    // cannot see these — the punctuation before 「，许不令」 is a clean left
    // boundary for 许不 as well — so they are caught by their ink instead: a
    // candidate that almost never appears outside a longer name is that name,
    // folded in when only one name could be meant and dropped when several
    // could (小野 is not a person; 小野美月 and 小野美花 are).
    let prefix_hosts = |g: usize| -> Vec<usize> {
        alive
            .iter()
            .copied()
            .filter(|&f| f != g && cands[f].0.starts_with(cands[g].0.as_str()))
            .collect()
    };
    for &g in &alive {
        if cands[g].0.chars().count() != 2 {
            continue;
        }
        if let Some(f) = full_of(&cands[g].0) {
            folded.entry(f).or_default().push(g);
            taken.insert(g);
            continue;
        }
        let hosts = prefix_hosts(g);
        let inside: u32 = hosts.iter().map(|&f| cands[f].1.count).sum();
        if inside * 4 >= cands[g].1.count * 3 {
            if let [f] = hosts[..] {
                folded.entry(f).or_default().push(g);
            }
            taken.insert(g);
        }
    }

    // Fold a 姓+尊称 form (齐先生, 苏姑娘) into the one full name that shares its
    // surname. Unlike a given name, an honorific shares no ink with the full
    // name — 齐先生 and 齐静春 are separate strings — so its whole count adds.
    // Only fires when exactly one full-name member could be meant, so 王先生 in
    // a book with two 王s stays its own node rather than guessing.
    let host_of = |t: &str, taken: &HashSet<usize>| -> Option<usize> {
        let surname = TITLES.iter().find_map(|suf| t.strip_suffix(suf))?;
        if surname.is_empty() {
            return None;
        }
        // The host is the one detected name that extends this surname (齐 →
        // 齐静春). Not required to be surname-table-shaped: 齐 need not be in the
        // list for 齐静春 to be the obvious referent, and the uniqueness guard
        // below is what keeps the fold honest.
        let mut hosts: Vec<usize> = alive
            .iter()
            .copied()
            .filter(|&f| {
                !taken.contains(&f)
                    && cands[f].0.starts_with(surname)
                    && cands[f].0.chars().count() > surname.chars().count()
                    // A real name, not another honorific on the same surname — else
                    // 齐先生 and 齐姑娘 would each veto the other's fold into 齐静春.
                    && !TITLES.iter().any(|suf| cands[f].0.ends_with(suf))
            })
            .collect();
        hosts.sort_by(|&x, &y| cands[y].1.count.cmp(&cands[x].1.count));
        match hosts[..] {
            [f] => Some(f),
            [f, g, ..]
                if SOVEREIGN.iter().any(|k| t.ends_with(k))
                    && cands[f].1.count >= cands[g].1.count * TITLE_DOMINANCE =>
            {
                Some(f)
            }
            _ => None,
        }
    };
    // A 姓+官家 form is judged by the full name it would fold into, not by the
    // island test: 赵官家 stands after punctuation 34% of the time (而赵官家,
    // 是赵官家), below the bar a bare word must clear, yet it can only ever be
    // the one 赵 the book is about.
    let title_shaped = |t: usize| {
        let name = cands[t].0.as_str();
        SOVEREIGN.iter().any(|suf| {
            name.strip_suffix(suf).is_some_and(|s| {
                let mut cs = s.chars();
                matches!((cs.next(), cs.next()), (Some(c), None) if SURNAMES.contains(c))
            })
        })
    };
    let titles: Vec<usize> = frequent
        .iter()
        .zip(&verdicts)
        .filter(|&(&i, v)| alive.contains(&i) || (v.variety && title_shaped(i)))
        .map(|(&i, _)| i)
        .collect();
    let mut titled: HashMap<usize, Vec<usize>> = HashMap::new();
    for &t in &titles {
        if taken.contains(&t) {
            continue;
        }
        if let Some(f) = host_of(&cands[t].0, &taken) {
            // Let in past the island test only as a name the book keeps using
            // for its host — 赵官家 is 78% of 赵玖 — not a stray 吴娘子 (10, the
            // empress) beside 吴玠 (833).
            if !alive.contains(&t) && cands[t].1.count * 10 < cands[f].1.count {
                continue;
            }
            titled.entry(f).or_default().push(t);
            taken.insert(t);
        }
    }

    // Fold 老+姓 (老宋 → 宋南山) into the one full name on that surname, the way
    // 齐先生 folds into 齐静春 — but only once the book has the host say it: a
    // surname is a family's, and across the corpus the one 楚 full name was not
    // always the 老楚 (龙族's is 楚子航's father), nor 路依依 老路 (上海堡垒 says
    // outright they are unrelated). Every fold the host's own lines vouched for
    // was right. A 姓+老师 form is not a rival host — 宋老师 is the same 宋南山 —
    // nor is anything else a role word makes of the surname.
    for &t in &alive {
        if taken.contains(&t) {
            continue;
        }
        let name = cands[t].0.as_str();
        let mut cs = name.chars();
        let surname = match (cs.next(), cs.next(), cs.next()) {
            (Some('老'), Some(s), None) if SURNAMES.contains(s) => s,
            _ => continue,
        };
        let mut hosts = alive.iter().copied().filter(|&f| {
            let host = cands[f].0.as_str();
            f != t
                && !taken.contains(&f)
                && host.starts_with(surname)
                && full_name_shaped(host)
                && !TITLES.iter().chain(ROLE_TAILS).any(|k| host.ends_with(k))
        });
        if let (Some(f), None) = (hosts.next(), hosts.next()) {
            if speaks_as(paras, name, &cands[f].0) {
                titled.entry(f).or_default().push(t);
                taken.insert(t);
                // The surname is now known to be this man's, so his class's 宋老师
                // is too. Unvouched it stays apart: 徐老师 is 徐芷若's mother.
                let teacher = format!("{surname}老师");
                if let Some(&m) = alive.iter().find(|&&i| cands[i].0 == teacher) {
                    titled.entry(f).or_default().push(m);
                    taken.insert(m);
                }
            }
        }
    }

    // Fold a 末字+亲昵 nickname (觉哥 → 封不觉, 树兄 → 吕树) into the one name
    // that ends in the same character. Unlike 齐先生 this shares ink with the
    // name it stands for — a given-name character, which a family does not
    // share the way it shares a surname — so it can be trusted where a bare
    // surname form cannot: across the corpus 徐老师 is 徐芷若's mother and 徐叔
    // is not 徐婉, while every 末字+亲昵 form found was its host. The count adds
    // whole, as with titles: 树兄 and 吕树 are separate strings.
    for &t in &alive {
        if taken.contains(&t) {
            continue;
        }
        let name = cands[t].0.as_str();
        let Some(x) = KIN_SUFFIXES.iter().find_map(|k| {
            let stem = name.strip_suffix(k)?;
            let mut cs = stem.chars();
            match (cs.next(), cs.next()) {
                (Some(c), None) if !NOT_A_GIVEN_CHAR.contains(c) => Some(c),
                _ => None,
            }
        }) else {
            continue;
        };
        let mut hosts = alive.iter().copied().filter(|&f| {
            let host = cands[f].0.as_str();
            let n = host.chars().count();
            f != t
                && !taken.contains(&f)
                && host.ends_with(x)
                // The final char must be a given-name char: 吕树 (surname-led)
                // or any three-plus name — never a two-char word like 大王,
                // whose 王 is the 王 of 王哥, a surname form.
                && (n >= 3 || host.chars().next().is_some_and(|c| SURNAMES.contains(c)))
                && n <= 4
                && !KIN_SUFFIXES.iter().any(|k| host.ends_with(k))
                && !TITLES.iter().any(|k| host.ends_with(k))
        });
        if let (Some(f), None) = (hosts.next(), hosts.next()) {
            titled.entry(f).or_default().push(t);
            taken.insert(t);
        }
    }

    // The same character twice is a pet name cut from a given name: 桐桐 is
    // 张述桐, when he is the one full name ending in it. Not a kinship word: 姑姑
    // is not 孙大姑.
    for &t in &alive {
        if taken.contains(&t) {
            continue;
        }
        let mut cs = cands[t].0.chars();
        let x = match (cs.next(), cs.next(), cs.next()) {
            (Some(a), Some(b), None) if a == b && !KIN_DOUBLED.contains(a) => a,
            _ => continue,
        };
        let mut hosts = alive.iter().copied().filter(|&f| {
            !taken.contains(&f) && full_name_shaped(&cands[f].0) && cands[f].0.ends_with(x)
        });
        if let (Some(f), None) = (hosts.next(), hosts.next()) {
            titled.entry(f).or_default().push(t);
            taken.insert(t);
        }
    }

    let mut members: Vec<Member> = alive
        .iter()
        .copied()
        .filter(|i| !taken.contains(i))
        .map(|f| {
            let mut mentions = cands[f].1.count;
            let mut aliases = Vec::new();
            for &g in folded.get(&f).map(Vec::as_slice).unwrap_or(&[]) {
                // A given-name hit inside the full name is the same ink; only
                // standalone uses add.
                mentions += cands[g].1.count.saturating_sub(cands[f].1.count);
                aliases.push(cands[g].0.clone());
            }
            for &t in titled.get(&f).map(Vec::as_slice).unwrap_or(&[]) {
                mentions += cands[t].1.count;
                aliases.push(cands[t].0.clone());
            }
            Member {
                name: cands[f].0.clone(),
                aliases,
                mentions,
            }
        })
        .collect();
    members.sort_by(|x, y| y.mentions.cmp(&x.mentions).then(x.name.cmp(&y.name)));
    // A numeral name is believed of the lead and no one else: 极品家丁's 林三 is
    // 林晚荣 under another name, and as a second man he took 洛凝's scenes from him.
    let lead = members.first().map(|m| m.name.clone());
    members.retain(|m| !numeral_given_name(&m.name) || Some(&m.name) == lead.as_ref());
    members.truncate(MAX_CAST);
    members
}

fn graph(paras: &[(usize, &str)], members: Vec<Member>) -> (Vec<Person>, Vec<Edge>, usize) {
    let n_chapters = paras.iter().map(|&(c, _)| c).max().map_or(0, |c| c + 1);
    let mut people: Vec<Person> = members
        .iter()
        .map(|m| Person {
            name: m.name.clone(),
            aliases: m.aliases.clone(),
            mentions: m.mentions,
            chapters: 0,
            first_chapter: 0,
            uncertain: false,
            evidence: Vec::new(),
            timeline: vec![0u32; TIMELINE_BUCKETS],
        })
        .collect();

    let mut pats: Vec<(String, usize)> = Vec::new();
    for (pid, m) in members.iter().enumerate() {
        pats.push((m.name.clone(), pid));
        for a in &m.aliases {
            pats.push((a.clone(), pid));
        }
    }
    let mut by_first: HashMap<char, Vec<usize>> = HashMap::new();
    for (i, (p, _)) in pats.iter().enumerate() {
        by_first
            .entry(p.chars().next().unwrap())
            .or_default()
            .push(i);
    }

    #[derive(Default)]
    struct Acc {
        weight: u32,
        hints: HashMap<&'static str, u32>,
        /// Two reservoirs, so the few relationship-revealing sentences aren't
        /// drowned by neutral co-locations. `strong` holds sentences with a bound
        /// appellation or a [`RELATION_CUES`] word; `weak` holds the rest. The
        /// model is handed strong first, weak only to top up. See [`add_evidence`].
        strong: Reservoir,
        weak: Reservoir,
    }
    let mut edges: HashMap<(usize, usize), Acc> = HashMap::new();
    let mut last_seen: Vec<Option<usize>> = vec![None; people.len()];
    let mut first_seen: Vec<Option<usize>> = vec![None; people.len()];
    // Per person, a tiered sample like the edges keep, for the same reason: a
    // lead's sentences are overwhelmingly 「他点点头」, and a uniform draw of
    // seventy of those tells the model nothing about who he is. One tier per
    // [`Stance`], best first.
    let mut solo: Vec<[Reservoir; 3]> = (0..people.len()).map(|_| Default::default()).collect();

    for &(ci, line) in paras {
        // Longest match wins and overlaps are dropped, so 李青 inside 李青山
        // does not put the wrong person in the scene.
        let mut hits: Vec<(usize, usize, usize)> = Vec::new(); // start, end, pid
        for (o, c) in line.char_indices() {
            if let Some(ids) = by_first.get(&c) {
                for &i in ids {
                    let (p, pid) = &pats[i];
                    if line[o..].starts_with(p.as_str()) {
                        hits.push((o, o + p.len(), *pid));
                    }
                }
            }
        }
        hits.sort_by(|x, y| x.0.cmp(&y.0).then(y.1.cmp(&x.1)));
        let mut kept: Vec<(usize, usize, usize)> = Vec::new();
        let mut end = 0;
        for h in hits {
            if h.0 >= end {
                end = h.1;
                kept.push(h);
            }
        }
        if kept.is_empty() {
            continue;
        }

        let bucket = if n_chapters == 0 {
            0
        } else {
            (ci * TIMELINE_BUCKETS / n_chapters).min(TIMELINE_BUCKETS - 1)
        };
        for &(_, _, pid) in &kept {
            people[pid].timeline[bucket] += 1;
            if last_seen[pid] != Some(ci) {
                last_seen[pid] = Some(ci);
                people[pid].chapters += 1;
                first_seen[pid].get_or_insert(ci);
            }
        }

        let mut bounds: Vec<usize> = vec![0];
        for (o, c) in line.char_indices() {
            if "。！？；".contains(c) {
                bounds.push(o + c.len_utf8());
            }
        }
        if *bounds.last().unwrap() < line.len() {
            bounds.push(line.len());
        }

        for w in bounds.windows(2) {
            let (s0, s1) = (w[0], w[1]);
            let mut pids: Vec<usize> = kept
                .iter()
                .filter(|h| h.0 >= s0 && h.0 < s1)
                .map(|h| h.2)
                .collect();
            pids.sort_unstable();
            pids.dedup();
            if pids.is_empty() {
                continue;
            }
            let raw = &line[s0..s1];
            let sent = raw.trim();
            // Every person in the sentence banks it, in the tier that says how
            // much it is about them: a scene with two people in it still says
            // something about each, but 「搜查克莱恩家的黑发绿瞳警官」 describes the
            // officer, and handed to 克莱恩's summary it made him one.
            if !has_clothing(sent) {
                let base = s0 + (raw.len() - raw.trim_start().len());
                let local: Vec<(usize, usize, usize)> = kept
                    .iter()
                    .filter(|h| h.0 >= s0 && h.0 < s1)
                    .map(|&(a, b, pid)| (a - base, b - base, pid))
                    .collect();
                for (pid, stance) in stances(sent, &local) {
                    solo[pid][stance as usize].push(ci, sent);
                }
            }
            if pids.len() < 2 {
                continue;
            }
            let present: Vec<&'static str> = APPELLATION
                .iter()
                .copied()
                .filter(|w| sent.contains(w))
                .collect();
            let mut cue_cached: Option<bool> = None;
            for x in 0..pids.len() {
                for y in x + 1..pids.len() {
                    let (pa, pb) = (pids[x], pids[y]);
                    // Bound to *these two*, not merely present in the sentence.
                    let hinted = if present.is_empty() {
                        Vec::new()
                    } else {
                        let names = |pid: usize| -> Vec<&str> {
                            std::iter::once(members[pid].name.as_str())
                                .chain(members[pid].aliases.iter().map(String::as_str))
                                .collect()
                        };
                        let (na, nb) = (names(pa), names(pb));
                        bound_hints(sent, &present, [&na, &nb], pids.len())
                    };
                    let acc = edges.entry((pa, pb)).or_default();
                    acc.weight += 2;
                    for &word in &hinted {
                        *acc.hints.entry(word).or_default() += 1;
                    }
                    // A sentence earns the strong reservoir if it says anything
                    // about the bond — a bound appellation, or a loose cue word.
                    if !hinted.is_empty() || *cue_cached.get_or_insert_with(|| has_cue(sent)) {
                        acc.strong.push(ci, sent);
                    } else {
                        acc.weak.push(ci, sent);
                    }
                }
            }
        }

        let mut para_pids: Vec<usize> = kept.iter().map(|h| h.2).collect();
        para_pids.sort_unstable();
        para_pids.dedup();
        for x in 0..para_pids.len() {
            for y in x + 1..para_pids.len() {
                edges
                    .entry((para_pids[x], para_pids[y]))
                    .or_default()
                    .weight += 1;
            }
        }
    }

    for (pid, p) in people.iter_mut().enumerate() {
        p.first_chapter = first_seen[pid].unwrap_or(0);
        // Telling sentences first, the rest of their own only to fill, mentions
        // only if that is still thin; then chronological, so the model reads a
        // life in the order it was lived.
        let mut ev = Vec::new();
        for tier in std::mem::take(&mut solo[pid]) {
            let need = MAX_EVIDENCE - ev.len();
            ev.extend(tier.items.into_iter().take(need));
        }
        ev.sort_by_key(|&(ci, _)| ci);
        p.evidence = ev;
    }
    let mut out: Vec<Edge> = edges
        .into_iter()
        .filter(|(_, acc)| acc.weight >= MIN_EDGE)
        .map(|((a, b), acc)| {
            let mut hints: Vec<(String, u32)> = acc
                .hints
                .into_iter()
                .map(|(w, c)| (w.to_string(), c))
                .collect();
            hints.sort_by(|x, y| y.1.cmp(&x.1).then(x.0.cmp(&y.0)));
            let label = crate::relation::from_hints(&hints).map(str::to_string);
            // Relationship-bearing sentences first; fill the rest with neutral
            // co-locations only if there is room, so the model reads mostly
            // signal. Then chronological order, so it can judge how the bond
            // *ends up* — friends who become lovers read as lovers.
            let mut evidence = acc.strong.items;
            if evidence.len() < MAX_EVIDENCE {
                let need = MAX_EVIDENCE - evidence.len();
                evidence.extend(acc.weak.items.into_iter().take(need));
            }
            evidence.sort_by_key(|&(ci, _)| ci);
            Edge {
                a,
                b,
                weight: acc.weight,
                hints,
                label,
                evidence,
            }
        })
        .collect();
    out.sort_by(|x, y| y.weight.cmp(&x.weight).then((x.a, x.b).cmp(&(y.a, y.b))));
    out.truncate(MAX_EDGES);

    (people, out, n_chapters)
}

/// Reduce the scan to the graph a reader sees: drop everyone below the density
/// floor, then fill [`TOP_CAST`] slots as two unioned rosters — the perennial
/// leads and the opening cast — mark the uncertain band, and renumber the edges.
///
/// `people` arrives sorted by mention count (see [`select`]). The leads are the
/// first [`PRIMARY_BY_COUNT`] survivors: the characters who carry the whole book.
/// The remaining slots are reserved for the most-mentioned characters who *debut
/// early* — that is what rescues a founder like 齐静春 whom a running total
/// buries under a thousand later chapters. Any slots the opening cast leaves
/// unfilled (a short book, a late-starting story) fall back to raw count.
fn prune(
    people: Vec<Person>,
    edges: Vec<Edge>,
    n_chapters: usize,
    removed: &[String],
    added: &[String],
) -> Cast {
    let density = |p: &Person| p.mentions as f32 / p.chapters.max(1) as f32;
    let is_added = |p: &Person| added.iter().any(|a| a == &p.name);
    let alive: Vec<usize> = (0..people.len())
        .filter(|&i| {
            !removed.contains(&people[i].name)
                && (is_added(&people[i]) || density(&people[i]) >= DENSITY_FLOOR)
        })
        .collect();
    // The leads: the first survivors in count order (people are count-sorted).
    let mut chosen: HashSet<usize> = alive.iter().take(PRIMARY_BY_COUNT).copied().collect();
    // The opening cast: highest-count survivors debuting in the first 5%. `alive`
    // is count-sorted, so this filter keeps count order — take until full.
    let early_cut = (n_chapters / EARLY_FRACTION).max(EARLY_FLOOR);
    let opening: Vec<usize> = alive
        .iter()
        .copied()
        .filter(|&i| !chosen.contains(&i) && people[i].first_chapter <= early_cut)
        .take(TOP_CAST.saturating_sub(chosen.len()))
        .collect();
    chosen.extend(opening);
    // Any slots still open (few early characters) fall back to raw count.
    for &i in &alive {
        if chosen.len() >= TOP_CAST {
            break;
        }
        chosen.insert(i);
    }
    // Reader-added characters are always kept regardless of TOP_CAST.
    for &i in &alive {
        if is_added(&people[i]) {
            chosen.insert(i);
        }
    }
    // Rebuild in count order so the graph's node order stays stable.
    let mut remap = vec![usize::MAX; people.len()];
    let mut kept: Vec<Person> = Vec::new();
    for (i, mut p) in people.into_iter().enumerate() {
        if !chosen.contains(&i) {
            continue;
        }
        p.uncertain = !is_added(&p) && density(&p) < DENSITY_SURE;
        remap[i] = kept.len();
        kept.push(p);
    }
    let edges = edges
        .into_iter()
        .filter(|e| remap[e.a] != usize::MAX && remap[e.b] != usize::MAX)
        .map(|e| Edge {
            a: remap[e.a],
            b: remap[e.b],
            ..e
        })
        .collect();
    Cast {
        people: kept,
        edges,
        relationship: None,
        version: SCAN_VERSION,
        ranked: Vec::new(),
    }
}

/// A cheap integer scramble (SplitMix64 finaliser, truncated) — a deterministic
/// stand-in for a random draw so a rescan reproduces the same evidence set,
/// which the cache relies on.
fn scramble(mut x: u64) -> u64 {
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d049bb133111eb);
    x ^ (x >> 31)
}

fn clip110(s: &str) -> String {
    let mut t: String = s.chars().take(110).collect();
    if t.len() < s.len() {
        t.push('…');
    }
    t
}

/// A uniform sample of at most [`MAX_EVIDENCE`] sentences by reservoir sampling.
/// The first [`MAX_EVIDENCE`] fill it; each later sentence replaces a
/// random-but-deterministic slot with the correct probability, so the kept set
/// spreads across the whole book — an evolving bond is seen from its first scene
/// to its last, not just the opening run the collector meets first. `seen` is the
/// running count of distinct sentences considered (the sampling denominator).
#[derive(Default)]
struct Reservoir {
    items: Vec<(usize, String)>,
    seen: u32,
}

impl Reservoir {
    fn push(&mut self, ci: usize, sent: &str) {
        let sent = clip110(sent);
        if self.items.iter().any(|(_, t)| *t == sent) {
            return;
        }
        let j = self.seen;
        self.seen += 1;
        if self.items.len() < MAX_EVIDENCE {
            self.items.push((ci, sent));
            return;
        }
        let r = (scramble(j as u64) % (j as u64 + 1)) as usize;
        if r < MAX_EVIDENCE {
            self.items[r] = (ci, sent);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::book::Span;

    #[test]
    fn numerals_and_you_stand_inside_a_full_name() {
        for name in ["林七夜", "徐有容", "王九九", "陈二狗", "闻人牧月"] {
            assert!(given_in_full_name(name), "{name}");
        }
        for junk in ["有容乃", "林有了", "我有容"] {
            assert!(!given_in_full_name(junk), "{junk}");
        }
        assert!(numeral_given_name("龙一"));
        for word in ["周一", "高三", "万一", "第一", "一二", "龙一号"] {
            assert!(!numeral_given_name(word), "{word}");
        }
    }

    fn story() -> String {
        let block = concat!(
            "　　「师妹，前面有妖兽。」林远说道。\n",
            "　　苏如雪答道：「师兄放心，如雪省得。」\n",
            "　　林远道：「小心。」\n",
            "　　「知道了。」苏如雪笑道。\n",
            "　　老者道：「小辈滚出去！」\n",
            "　　林远淡淡道:「前辈息怒。」\n",
            "　　苏如雪看着林远问道：「疼吗？」\n",
            "　　听见这话，苏如雪问道：「当真？」\n",
            "　　如雪道：「嗯。」\n",
            "　　林远把苏如雪拉到身后，说道：「师妹，退后。」\n",
        );
        block.repeat(4)
    }

    /// Two chapters built by hand: the chapter detector needs a real book's
    /// worth of titles to commit, and this test is about the cast, not about
    /// title detection.
    fn scan_story() -> Cast {
        let half = story();
        let text = half.repeat(2);
        let chapters: Vec<Chapter> = (0..2)
            .map(|i| Chapter {
                index: i,
                number: None,
                title: format!("第{}章", i + 1),
                span: Span {
                    start: i * half.len(),
                    end: (i + 1) * half.len(),
                },
                body_start: i * half.len(),
            })
            .collect();
        scan(&text, &chapters, 2)
    }

    #[test]
    fn dialogue_names_survive_and_formulas_do_not() {
        let cast = scan_story();
        let names: Vec<&str> = cast.people.iter().map(|p| p.name.as_str()).collect();
        assert!(names.contains(&"林远"), "got {names:?}");
        assert!(names.contains(&"苏如雪"), "got {names:?}");
        // 老者 is a role, 淡淡 is an adverb, 远淡淡 is a crossing fragment,
        // and no pronoun ever speaks its way into the cast.
        for bad in ["老者", "淡淡", "远淡淡", "他", "林远淡淡"] {
            assert!(
                !names.contains(&bad),
                "{bad} should not be a person: {names:?}"
            );
        }
    }

    #[test]
    fn a_given_name_folds_into_its_full_name() {
        let cast = scan_story();
        let su = cast
            .people
            .iter()
            .find(|p| p.name == "苏如雪")
            .expect("苏如雪");
        assert_eq!(su.aliases, vec!["如雪".to_string()]);
        // And the bare name is not a second person.
        assert!(!cast.people.iter().any(|p| p.name == "如雪"));
    }

    #[test]
    fn who_stands_with_whom_carries_evidence_and_appellation() {
        let cast = scan_story();
        let lin = cast.people.iter().position(|p| p.name == "林远").unwrap();
        let su = cast.people.iter().position(|p| p.name == "苏如雪").unwrap();
        let e = cast
            .edges
            .iter()
            .find(|e| (e.a == lin && e.b == su) || (e.a == su && e.b == lin))
            .expect("edge 林远-苏如雪");
        assert!(e.weight > 0);
        assert!(
            e.hints.iter().any(|(w, _)| w == "师妹"),
            "hints: {:?}",
            e.hints
        );
        assert!(!e.evidence.is_empty());
        // 师妹/师兄 are same-sect terms: the rules label this edge with no model.
        assert_eq!(e.label.as_deref(), Some("同门"), "hints: {:?}", e.hints);
    }

    #[test]
    fn presence_is_tracked_per_chapter() {
        let cast = scan_story();
        let lin = cast.people.iter().find(|p| p.name == "林远").unwrap();
        assert_eq!(lin.chapters, 2);
        assert_eq!(lin.first_chapter, 0);
    }

    #[test]
    fn frequent_two_character_name_can_survive_a_slightly_weak_island_rate() {
        let real_name = Stat {
            count: 1000,
            boundary: 350,
            boundary_r: 120,
            object: 80,
            ..Stat::default()
        };
        assert!(strong_two_char_name("张雅", &real_name, 1000));

        let prose_fragment = Stat {
            count: 1000,
            boundary: 350,
            boundary_r: 120,
            object: 5,
            ..Stat::default()
        };
        assert!(!strong_two_char_name("张开", &prose_fragment, 1000));
    }

    /// A candidate with varied neighbours on both sides and the given rates,
    /// as fractions of `count`.
    fn cand(name: &str, count: u32, left: f32, right: f32, object: f32) -> (String, Stat) {
        let pct = |f: f32| (count as f32 * f) as u32;
        (
            name.to_string(),
            Stat {
                count,
                left: "，。「」".chars().collect(),
                right: "看说想，".chars().collect(),
                boundary: pct(left),
                boundary_r: pct(right),
                object: pct(object),
                ..Stat::default()
            },
        )
    }

    /// The rules on candidate statistics alone, with no text to read.
    fn select(cands: &[(String, Stat)]) -> Vec<Member> {
        super::select(cands, &[])
    }

    fn by_name<'a>(members: &'a [Member], name: &str) -> Option<&'a Member> {
        members.iter().find(|m| m.name == name)
    }

    #[test]
    fn an_aunt_is_whoever_the_scene_calls_one() {
        let paras = [(0, "他对阿姨说，他也对陈平安说。"), (0, "他看着阿姨，又看着陈平安。")];
        let names: Vec<String> = candidates(&paras).into_iter().map(|(n, _)| n).collect();
        assert!(names.iter().any(|n| n == "陈平安"), "{names:?}");
        assert!(!names.iter().any(|n| n == "阿姨"), "{names:?}");
    }

    #[test]
    fn a_doubled_character_is_the_pet_name_of_the_one_who_ends_in_it() {
        let members = select(&[
            cand("张述桐", 500, 0.8, 0.2, 0.2),
            cand("桐桐", 60, 0.8, 0.2, 0.2),
            cand("孙大姑", 500, 0.8, 0.2, 0.2),
            cand("姑姑", 60, 0.8, 0.2, 0.2),
        ]);
        let zhang = by_name(&members, "张述桐").expect("张述桐 should be a person");
        assert!(zhang.aliases.contains(&"桐桐".to_string()), "{:?}", zhang.aliases);
        assert!(by_name(&members, "桐桐").is_none());
        assert!(by_name(&members, "姑姑").is_some());
    }

    #[test]
    fn a_full_name_its_fragments_lean_on_is_not_lost() {
        // 冬日重现, measured: 张述桐 almost never ends a clause (张述桐想、
        // 张述桐看), so the right-edge test killed him while 张述 and 述桐
        // lived on his ink and became two people.
        let members = select(&[
            cand("张述桐", 18749, 0.841, 0.017, 0.014),
            cand("张述", 18753, 0.841, 0.0, 0.014),
            // 述桐 stands alone 808 times, as a vocative.
            ("述桐".to_string(), Stat {
                count: 19557,
                left: "，。「」".chars().collect(),
                right: "看说想，".chars().collect(),
                boundary: 430,
                boundary_r: 625,
                object: 54,
                ..Stat::default()
            }),
        ]);
        let zhang = by_name(&members, "张述桐").expect("张述桐 should be a person");
        assert!(zhang.aliases.contains(&"述桐".to_string()), "{:?}", zhang.aliases);
        assert!(zhang.aliases.contains(&"张述".to_string()), "{:?}", zhang.aliases);
        assert!(by_name(&members, "述桐").is_none());
        assert!(by_name(&members, "张述").is_none());
    }

    #[test]
    fn a_name_with_a_verb_stuck_to_it_is_not_rescued() {
        // 陈歌看 accounts for 3% of 陈歌: the verb is stuck to the name, not
        // part of it. This is what the right-edge test exists to stop.
        let members = select(&[
            cand("陈歌", 28563, 0.6, 0.1, 0.05),
            cand("陈歌看", 858, 0.838, 0.0, 0.029),
        ]);
        assert!(by_name(&members, "陈歌").is_some());
        assert!(by_name(&members, "陈歌看").is_none());
    }

    #[test]
    fn a_nickname_on_the_last_given_char_folds_into_its_name() {
        // 大王饶命: 陈祖安 calls 吕树 树兄, 成秋巧 calls him 树哥.
        let members = select(&[
            cand("吕树", 32150, 0.6, 0.1, 0.05),
            cand("树兄", 817, 0.6, 0.3, 0.05),
            cand("树哥", 138, 0.6, 0.3, 0.05),
        ]);
        let lv = by_name(&members, "吕树").expect("吕树");
        assert!(lv.aliases.contains(&"树兄".to_string()), "{:?}", lv.aliases);
        assert!(lv.aliases.contains(&"树哥".to_string()), "{:?}", lv.aliases);
        assert_eq!(lv.mentions, 32150 + 817 + 138);
    }

    #[test]
    fn a_nickname_two_names_could_claim_stays_apart() {
        // 惊悚乐园: 觉哥 is 封不觉, but so is the pun 疯不觉 — two names end in
        // 觉, and the rule does not guess between them.
        let members = select(&[
            cand("封不觉", 21104, 0.6, 0.1, 0.05),
            cand("疯不觉", 460, 0.6, 0.1, 0.05),
            cand("觉哥", 7638, 0.6, 0.3, 0.05),
        ]);
        assert!(by_name(&members, "觉哥").is_some());
    }

    #[test]
    fn kinship_words_are_not_nicknames() {
        // 大哥 is an elder brother or a gang boss, not a cut of 张大's name;
        // and a two-char word like 大王 has no given-name char to be cut from.
        let members = select(&[
            cand("张大", 3000, 0.6, 0.1, 0.05),
            cand("大哥", 900, 0.6, 0.3, 0.05),
            cand("大王", 2600, 0.6, 0.1, 0.05),
            cand("王哥", 300, 0.6, 0.3, 0.05),
        ]);
        assert!(by_name(&members, "大哥").is_some());
        assert!(by_name(&members, "王哥").is_some());
    }

    #[test]
    fn lao_and_a_surname_folds_into_the_one_full_name() {
        // 冬日重现: the class calls 宋南山 老宋, and 宋老师 is him too, not a
        // second 宋 the fold has to choose between.
        let cands = [
            cand("宋南山", 600, 0.6, 0.1, 0.05),
            cand("老宋", 1288, 0.6, 0.3, 0.05),
            cand("宋老师", 106, 0.6, 0.3, 0.05),
        ];
        let line = "“老宋是你能喊的，没大没小。”宋南山浓眉一竖。";
        assert!(by_name(&select(&cands), "老宋").is_some(), "no line of his, no fold");
        let members = super::select(&cands, &[(0, line)]);
        let song = by_name(&members, "宋南山").expect("宋南山");
        assert!(song.aliases.contains(&"老宋".to_string()), "{:?}", song.aliases);
        assert!(by_name(&members, "老宋").is_none());
    }

    #[test]
    fn a_host_calling_out_to_lao_is_someone_else() {
        // 你赛博在哪儿了: 张海生 talks *to* 老张, so they are two people.
        let cands = [cand("张海生", 204, 0.6, 0.1, 0.05), cand("老张", 116, 0.6, 0.3, 0.05)];
        let line = "张海生扫了他一眼，冷笑道，“老张，你有没有想过？”";
        assert!(by_name(&super::select(&cands, &[(0, line)]), "老张").is_some());
    }

    #[test]
    fn lao_and_a_surname_two_names_could_claim_stays_apart() {
        let members = select(&[
            cand("萧湘儿", 3000, 0.6, 0.1, 0.05),
            cand("萧绮", 1500, 0.6, 0.1, 0.05),
            cand("萧庭", 900, 0.6, 0.1, 0.05),
            cand("萧思凝", 900, 0.6, 0.1, 0.05),
            cand("老萧", 365, 0.6, 0.3, 0.05),
        ]);
        assert!(by_name(&members, "老萧").is_some());
    }

    #[test]
    fn a_surname_and_a_title_do_not_make_one_person() {
        // 冬日重现: 徐老师 is 徐芷若's mother. A surname form names a family, so
        // it is never folded on the surname alone.
        let members = select(&[
            cand("徐芷若", 551, 0.6, 0.1, 0.05),
            cand("徐老师", 185, 0.6, 0.3, 0.05),
        ]);
        assert!(by_name(&members, "徐老师").is_some());
    }

    #[test]
    fn the_emperor_title_folds_into_the_surname_that_outweighs_the_rest() {
        // 绍宋: 赵官家 is 赵玖, though 赵鼎 shares the surname, and it stands
        // after punctuation only 34% of the time (而赵官家, 是赵官家).
        let members = select(&[
            cand("赵玖", 4975, 0.76, 0.02, 0.05),
            cand("赵鼎", 569, 0.6, 0.1, 0.05),
            cand("赵官家", 3873, 0.34, 0.1, 0.05),
        ]);
        let zhao = by_name(&members, "赵玖").expect("赵玖");
        assert!(zhao.aliases.contains(&"赵官家".to_string()), "{:?}", zhao.aliases);
        assert!(by_name(&members, "赵官家").is_none());
    }

    #[test]
    fn the_emperor_title_stays_apart_when_no_one_outweighs() {
        let members = select(&[
            cand("赵玖", 1000, 0.6, 0.1, 0.05),
            cand("赵鼎", 400, 0.6, 0.1, 0.05),
            cand("赵官家", 600, 0.6, 0.1, 0.05),
        ]);
        let zhao = by_name(&members, "赵玖").expect("赵玖");
        assert!(!zhao.aliases.contains(&"赵官家".to_string()), "{:?}", zhao.aliases);
    }

    #[test]
    fn an_ordinary_title_still_needs_the_one_full_name() {
        // 大秦帝国: 白姑娘 is not 白起 just because he outnumbers 白雪.
        let members = select(&[
            cand("白起", 3000, 0.6, 0.1, 0.05),
            cand("白雪", 300, 0.6, 0.1, 0.05),
            cand("白姑娘", 200, 0.6, 0.3, 0.05),
        ]);
        let bai = by_name(&members, "白起").expect("白起");
        assert!(!bai.aliases.contains(&"白姑娘".to_string()), "{:?}", bai.aliases);
    }

    /// A candidate's statistics at the given rates, as fractions of `count`.
    fn stat(count: u32, left: f32, right: f32, object: f32) -> Stat {
        cand("", count, left, right, object).1
    }

    #[test]
    fn a_full_name_in_a_chronicle_clears_a_lower_left_edge() {
        // 绍宋's 韩世忠: 39.7% after punctuation, 而韩世忠 and 是韩世忠 the rest.
        let han = stat(1674, 0.397, 0.12, 0.06);
        assert!(verdict("韩世忠", &han, 0).alive());
        // The same numbers on a surname and a title are not a full name.
        assert!(!verdict("董小姐", &han, 0).island);
        assert!(!verdict("彭师傅", &han, 0).island);
        // Nor on a string that never ends a clause.
        assert!(!verdict("韩世忠", &stat(1674, 0.397, 0.05, 0.06), 0).island);
    }

    #[test]
    fn zhong_ends_a_full_name_but_not_a_phrase() {
        assert!(middle_in_full_name("杨沂中"));
        for phrase in ["其中", "心中", "之中", "人群中", "他心中"] {
            assert!(!middle_in_full_name(phrase), "{phrase}");
        }
    }
}

#[cfg(test)]
mod binding {
    use super::*;

    fn bind(sent: &str, names: &[&str]) -> Vec<&'static str> {
        bind_n(sent, names, 2)
    }

    /// `names` is the pair, one name each.
    fn bind_n(sent: &str, names: &[&str], crowd: usize) -> Vec<&'static str> {
        let present: Vec<&'static str> = APPELLATION
            .iter()
            .copied()
            .filter(|w| sent.contains(w))
            .collect();
        bound_hints(sent, &present, [&names[..1], &names[1..]], crowd)
    }

    #[test]
    fn a_possessive_names_a_third_party_not_the_pair() {
        // 剑来 ch.222 — this one sentence labelled 崔瀺 ↔ 李槐 亲子, because the
        // old bag-of-words counted 爹 and 爷爷 as if the two were kin to *each
        // other*. They are each kin to someone absent.
        let s = "就还有李槐他爹，更别提还有崔瀺的爷爷";
        assert!(bind(s, &["崔瀺", "李槐"]).is_empty());
    }

    #[test]
    fn a_stranger_in_a_possessive_says_nothing_either() {
        // 剑来 ch.55 — 爷爷 belongs to 杨家铺子, and this labelled the book's two
        // leads 亲子.
        let s = "很小的时候，杨家铺子的杨爷爷就曾经叮嘱过我";
        assert!(bind(s, &["陈平安", "宁姚"]).is_empty());
    }

    #[test]
    fn a_copula_makes_a_possessive_speak_about_the_pair() {
        // 剑来 ch.365 — the possessive is 杨老头的, but 郑大风是 makes it a claim
        // about the two of them, and this is a correct 师徒.
        let s = "郑大风是杨老头的嫡传弟子！";
        assert_eq!(bind(s, &["郑大风", "杨老头"]), vec!["弟子"]);
    }

    #[test]
    fn an_adverb_may_sit_between_the_subject_and_its_copula() {
        // 剑来 — true 师徒 statements with 终究 and a title before the owner.
        let s = "小姑娘裴钱终究是陈平安的拳法弟子";
        assert_eq!(bind(s, &["陈平安", "裴钱"]), vec!["弟子"]);
        let s = "而曹晴朗又是小师弟陈平安的嫡传弟子。";
        assert_eq!(bind(s, &["陈平安", "曹晴朗"]), vec!["弟子"]);
    }

    #[test]
    fn a_titled_subject_is_still_that_person() {
        // 元尊 — 郗菁 is 苍渊's second disciple, said under her title.
        let s = "郗菁大人是苍渊大尊所收的二弟子，大弟子是颛烛大人";
        assert_eq!(bind(s, &["郗菁", "苍渊"]), vec!["弟子"]);
    }

    #[test]
    fn a_pronoun_owner_stands_for_the_other_member() {
        // 异兽迷城 — 他 is 王子凯. Dropping pronoun owners lost these, the 朋友
        // label with them, and 王子凯 slapping 高阳's shoulder became romance.
        let s = "王子凯曾不止一次强调过：高阳是他最好的也是唯一的朋友。";
        assert_eq!(bind(s, &["高阳", "王子凯"]), vec!["朋友"]);
        let s = "“好朋友本来就可以不止一个呀，你看，王子凯也是我的好朋友";
        assert!(bind(s, &["高阳", "王子凯"]).contains(&"朋友"));
        // The price, pinned so it stays visible: here 他 is 路青怜's father.
        let s = "张述桐一直想不通那个男人为什么要这么做，路青怜是他的亲生女儿";
        assert_eq!(bind(s, &["张述桐", "路青怜"]), vec!["女儿"]);
    }

    #[test]
    fn a_copula_must_stand_right_before_the_owner() {
        // 冬日重现 — the 是 of 是怎么 is no copula; this and the 父亲 below
        // labelled both heroines 亲子.
        let s = "张述桐其实一直好奇路青怜是怎么说服了她的奶奶";
        assert!(bind(s, &["张述桐", "路青怜"]).is_empty());
        // 冬日重现 — 圈子 owns the 主人, not 张述桐.
        let s = "顾秋绵当然是圈子的主人，她们冷场的时候，张述桐也正好走回座位上";
        assert!(bind(s, &["张述桐", "顾秋绵"]).is_empty());
    }

    #[test]
    fn the_owner_must_be_the_other_member() {
        // 剑来 — the 弟子 is 齐先生's, and 崔东山 is only the one being contrasted.
        let s = "崔东山怎么样，我管不着，但是你李槐是齐先生的弟子";
        assert!(bind(s, &["崔东山", "李槐"]).is_empty());
        // 冬日重现 — 是 belongs to what 张述桐 knows, not to 张述桐.
        let s = "张述桐知道是另一具无名的棺材里装着路青怜父亲的骨灰";
        assert!(bind(s, &["张述桐", "路青怜"]).is_empty());
    }

    #[test]
    fn a_denied_bond_is_not_a_bond() {
        let s = "这句话的意思是——张述桐依然不是路青怜的对手，特指体能。";
        assert!(bind(s, &["张述桐", "路青怜"]).is_empty());
    }

    #[test]
    fn direct_address_is_the_strongest_position() {
        assert_eq!(bind("“师父，我错了。", &["陈平安", "裴钱"]), vec!["师父"]);
    }

    #[test]
    fn apposition_says_what_one_person_is_not_what_the_two_are() {
        // 剑来 ch.2 — 刘羡阳 really is a 徒弟, of 老姚, who is not in this pair.
        // Reading apposition as a pair bond made 陈平安 his master.
        let s = "嫌弃少年没有悟性，远远不如大徒弟刘羡阳";
        assert!(bind(s, &["陈平安", "刘羡阳"]).is_empty());
    }

    #[test]
    fn a_dropped_de_is_still_a_possessive() {
        // 剑来 ch.288 — 宁姚爹娘 is 宁姚's parents. Read as apposition it made the
        // book's two leads 亲子.
        let s = "陈平安同样一句无心之言，是对宁姚爹娘说的那句";
        assert!(bind(s, &["陈平安", "宁姚"]).is_empty());
    }

    #[test]
    fn address_needs_the_pair_to_be_alone_in_the_sentence() {
        // With a third person present there is no telling who is being called
        // 师父, and the hint would be handed to all three pairs at once.
        let s = "“师父，我错了。";
        assert_eq!(bind_n(s, &["陈平安", "裴钱"], 2), vec!["师父"]);
        assert!(bind_n(s, &["陈平安", "裴钱"], 3).is_empty());
    }

    #[test]
    fn a_loose_appellation_in_the_prose_is_dropped() {
        // 朋友 floating in narration, bound to neither — exactly what used to
        // flood every edge in a dialogue-heavy book.
        let s = "两人在街角分开，稚圭接过水桶去往泥瓶巷，朋友之间总是如此";
        assert!(bind(s, &["稚圭", "刘羡阳"]).is_empty());
    }

    #[test]
    fn a_compound_never_fakes_an_address() {
        // 姑娘 must not read as a vocative 娘, and 骂娘 must not read as kin.
        // Both are why 娘 left APPELLATION, but the binding holds regardless.
        for s in ["“姑娘，请留步。", "阮邛莫名其妙骂娘起来"] {
            assert!(!bind(s, &["阮邛", "齐静春"]).iter().any(|w| *w == "娘"));
        }
    }
}

#[cfg(test)]
mod background {
    use super::*;

    /// Each name's stance, found the way [`graph`] finds them: by plain match.
    fn stance_of(sent: &str, names: &[&str]) -> Vec<Stance> {
        let mut hits: Vec<(usize, usize, usize)> = Vec::new();
        for (pid, n) in names.iter().enumerate() {
            for (o, _) in sent.match_indices(n) {
                hits.push((o, o + n.len(), pid));
            }
        }
        hits.sort();
        let got = stances(sent, &hits);
        (0..names.len()).map(|pid| got[&pid]).collect()
    }

    #[test]
    fn a_subject_whose_clause_says_who_they_are_tells() {
        assert_eq!(
            stance_of("出身“值夜者”的克莱恩对此相当了解。", &["克莱恩"]),
            [Stance::Tells]
        );
        assert_eq!(
            stance_of(
                "他的行踪，就算克莱恩在灰雾之上也只能窥见一二。",
                &["克莱恩"]
            ),
            [Stance::Topic]
        );
    }

    #[test]
    fn a_name_inside_someone_elses_description_is_only_a_mention() {
        assert_eq!(
            stance_of(
                "正是之前搜查克莱恩家的黑发绿瞳警官，刚才两人在楼上已经见过一面。",
                &["克莱恩"]
            ),
            [Stance::Aside]
        );
        assert_eq!(
            stance_of("对不清楚克莱恩原本身份的存在来说。", &["克莱恩"]),
            [Stance::Aside]
        );
    }

    #[test]
    fn a_cue_in_another_clause_is_not_about_this_subject() {
        // 身份 belongs to the first clause, the subject to the second.
        assert_eq!(
            stance_of(
                "依靠着这层身份带来的认知，克莱恩没有立刻放弃。",
                &["克莱恩"]
            ),
            [Stance::Topic]
        );
    }

    #[test]
    fn the_first_subject_owns_the_clause_unless_they_are_joined() {
        assert_eq!(
            stance_of(
                "伦纳德发现克莱恩保持着冷峻斯文的形象。",
                &["伦纳德", "克莱恩"]
            ),
            [Stance::Topic, Stance::Aside]
        );
        assert_eq!(
            stance_of("高阳和王子凯一起走出了门。", &["高阳", "王子凯"]),
            [Stance::Topic, Stance::Topic]
        );
        // A later clause has its own subject.
        assert_eq!(
            stance_of("伦纳德点点头，克莱恩笑了笑。", &["伦纳德", "克莱恩"]),
            [Stance::Topic, Stance::Topic]
        );
    }
}
