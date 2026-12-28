import type { Cue } from "./subtitleCues";

export type Word = { word: string; pinyin: string; meaning: string };
export type Dictionary = ReadonlyMap<string, Word>;
const HAN = /^\p{Unified_Ideograph}$/u;
const MAX_WORD = 12;
const tones = ["", "\u0304", "\u0301", "\u030c", "\u0300", ""];
// Accept one correctly placed mark or a tone number. Unmarked syllables are neutral.
const syllables = new Set(`a ai an ang ao ba bai ban bang bao bei ben beng bi bian biao bie bin bing bo bu
ca cai can cang cao ce cen ceng cha chai chan chang chao che chen cheng chi chong chou chu chua chuai chuan chuang chui chun chuo ci cong cou cu cuan cui cun cuo
da dai dan dang dao de dei den deng di dia dian diao die ding diu dong dou du duan dui dun duo
e ei en eng er fa fan fang fei fen feng fo fou fu ga gai gan gang gao ge gei gen geng gong gou gu gua guai guan guang gui gun guo
ha hai han hang hao he hei hen heng hong hou hu hua huai huan huang hui hun huo
ji jia jian jiang jiao jie jin jing jiong jiu ju juan jue jun ka kai kan kang kao ke ken keng kong kou ku kua kuai kuan kuang kui kun kuo
la lai lan lang lao le lei leng li lia lian liang liao lie lin ling liu lo long lou lu luan lun luo lü lüe
ma mai man mang mao me mei men meng mi mian miao mie min ming miu mo mou mu
na nai nan nang nao ne nei nen neng ni nian niang niao nie nin ning niu nong nou nu nuan nuo nü nüe
o ou pa pai pan pang pao pei pen peng pi pian piao pie pin ping po pou pu
qi qia qian qiang qiao qie qin qing qiong qiu qu quan que qun ran rang rao re ren reng ri rong rou ru rua ruan rui run ruo
sa sai san sang sao se sen seng sha shai shan shang shao she shei shen sheng shi shou shu shua shuai shuan shuang shui shun shuo si song sou su suan sui sun suo
ta tai tan tang tao te teng ti tian tiao tie ting tong tou tu tuan tui tun tuo
wa wai wan wang wei wen weng wo wu xi xia xian xiang xiao xie xin xing xiong xiu xu xuan xue xun
ya yan yang yao ye yi yin ying yo yong you yu yuan yue yun
za zai zan zang zao ze zei zen zeng zha zhai zhan zhang zhao zhe zhei zhen zheng zhi zhong zhou zhu zhua zhuai zhuan zhuang zhui zhun zhuo zi zong zou zu zuan zui zun zuo`.split(/\s+/));

function marked(raw: string): string | undefined {
  const syllable = raw.toLowerCase().replace(/u:|v/g, "ü").normalize("NFC");
  const match = /^([a-zü]+)([0-5])$/.exec(syllable);
  const plain = match ? match[1] : syllable.normalize("NFD").replace(/[\u0300\u0301\u0304\u030c]/g, "").normalize("NFC");
  if (!syllables.has(plain)) return;
  const preferred = plain.search(/[ae]|ou/);
  const index = preferred >= 0 ? preferred : plain.search(/[iouü][^iouü]*$/);
  const place = (tone: string) => (plain.slice(0, index + 1) + tone + plain.slice(index + 1)).normalize("NFC");
  if (match) return place(tones[Number(match[2])]);
  if (tones.some(tone => place(tone) === syllable)) return syllable;
}

export function entry(word: unknown, spelling: unknown, meaning: unknown): Word | undefined {
  if (typeof word !== "string" || !word || word.length > MAX_WORD * 2 || typeof spelling !== "string" ||
      spelling.length > MAX_WORD * 10 || typeof meaning !== "string" || meaning.length > 100 ||
      /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(meaning)) return;
  const chars = Array.from(word);
  if (chars.length > MAX_WORD || !chars.every(c => HAN.test(c))) return;
  const syllables = spelling.split(" ").map(marked);
  if (syllables.length !== chars.length || syllables.some(s => !s)) return;
  return { word, pinyin: syllables.join(" "), meaning };
}

/** A UTF-8 TSV list belongs only to this play. Reject the whole file on a malformed
 *  row or a duplicate word. Different readings require different contextual phrases. */
export function pronunciationList(text: string): Dictionary | null {
  const result = new Map<string, Word>();
  for (const row of text.split(/\r\n?|\n/)) {
    if (!row.trim()) continue;
    if (row.length > 256 || result.size >= 20_000) return null;
    const [word, pinyin, meaning = "", extra] = row.split("\t");
    const item = entry(word, pinyin, meaning);
    if (!item || extra !== undefined || result.has(word)) return null;
    result.set(word, item);
  }
  return result.size ? result : null;
}

// Original starter list. Use dictionary tones, not connected-speech tone changes.
// Leave isolated ambiguous forms such as 行, 重, 长 and 乐 without a single reading.
const basics = new Map<string, Word>();
for (const row of `你好|nǐ hǎo|hello
您好|nín hǎo|hello (polite)
大家好|dà jiā hǎo|hello everyone
早上好|zǎo shang hǎo|good morning
晚安|wǎn ān|good night
谢谢/謝謝|xiè xie|thank you
不客气/不客氣|bù kè qi|you’re welcome
对不起/對不起|duì bu qǐ|sorry
没关系/沒關係|méi guān xi|it’s all right
再见/再見|zài jiàn|goodbye
欢迎/歡迎|huān yíng|welcome
朋友|péng you|friend
家人|jiā rén|family
妈妈/媽媽|mā ma|mother
爸爸|bà ba|father
孩子|hái zi|child
先生|xiān sheng|Mr.
老师/老師|lǎo shī|teacher
学生/學生|xué sheng|student
学校/學校|xué xiào|school
医生/醫生|yī shēng|doctor
医院/醫院|yī yuàn|hospital
我们/我們|wǒ men|we
你们/你們|nǐ men|you (plural)
他们/他們|tā men|they
她们/她們|tā men|they
大家|dà jiā|everyone
自己|zì jǐ|oneself
什么/什麼|shén me|what
为什么/為什麼|wèi shén me|why
怎么/怎麼|zěn me|how
哪里/哪裡/哪裏|nǎ lǐ|where
这里/這裡/這裏|zhè lǐ|here
那里/那裡/那裏|nà lǐ|there
现在/現在|xiàn zài|now
今天|jīn tiān|today
昨天|zuó tiān|yesterday
明天|míng tiān|tomorrow
时间/時間|shí jiān|time
时候/時候|shí hou|time or moment
早上|zǎo shang|morning
晚上|wǎn shang|evening
一起|yī qǐ|together
一下|yī xià|a little while
一直|yī zhí|all along
已经/已經|yǐ jīng|already
因为/因為|yīn wèi|because
所以|suǒ yǐ|therefore
但是|dàn shì|but
如果|rú guǒ|if
不是|bù shì|is not
没有/沒有|méi yǒu|do not have
可以|kě yǐ|may or can
知道|zhī dào|know
不知道|bù zhī dào|do not know
明白|míng bai|understand
觉得/覺得|jué de|feel or think
好的|hǎo de|all right
好吧|hǎo ba|okay
很好|hěn hǎo|very good
学习/學習|xué xí|study
喜欢/喜歡|xǐ huan|like
希望|xī wàng|hope
相信|xiāng xìn|believe
需要|xū yào|need
工作|gōng zuò|work
问题/問題|wèn tí|question or problem
事情|shì qing|matter or affair
小心|xiǎo xīn|be careful
等一下|děng yī xià|wait a moment
回家|huí jiā|go home
回来/回來|huí lái|come back
出去|chū qù|go out
进来/進來|jìn lái|come in
看见/看見|kàn jiàn|see
听见/聽見|tīng jiàn|hear
说话/說話|shuō huà|speak
睡觉/睡覺|shuì jiào|sleep
吃饭/吃飯|chī fàn|eat a meal
开心/開心|kāi xīn|happy
高兴/高興|gāo xìng|glad
漂亮|piào liang|beautiful
世界|shì jiè|world
中国/中國|zhōng guó|China
中文|zhōng wén|Chinese language
汉语/漢語|hàn yǔ|Chinese language
汉字/漢字|hàn zì|Chinese character
拼音|pīn yīn|pinyin
电影/電影|diàn yǐng|movie
电视/電視|diàn shì|television
字幕|zì mù|subtitles
银行/銀行|yín háng|bank
行走|xíng zǒu|walk
不行|bù xíng|won’t do
自行车/自行車|zì xíng chē|bicycle
重新|chóng xīn|again
重复/重複|chóng fù|repeat
重要|zhòng yào|important
重量|zhòng liàng|weight
长大/長大|zhǎng dà|grow up
长江/長江|cháng jiāng|Yangtze River
长城/長城|cháng chéng|Great Wall
音乐/音樂|yīn yuè|music
快乐/快樂|kuài lè|happy
我|wǒ|I or me
你|nǐ|you
您|nín|you (polite)
他|tā|he
她|tā|she
它|tā|it
人|rén|person
家|jiā|home
是|shì|be
在|zài|at
有|yǒu|have
很|hěn|very
也|yě|also
吗/嗎|ma|question particle
爱/愛|ài|love
想|xiǎng|think or want
来/來|lái|come
去|qù|go
回|huí|return
走|zǒu|walk
吃|chī|eat
听/聽|tīng|listen
等|děng|wait
请/請|qǐng|please
小|xiǎo|small
多|duō|many
太|tài|too
天|tiān|day or sky
年|nián|year
月|yuè|month or moon
日|rì|day or sun
水|shuǐ|water
火|huǒ|fire
山|shān|mountain
雨|yǔ|rain
心|xīn|heart
钱/錢|qián|money
一|yī|one
二|èr|two
三|sān|three
四|sì|four
五|wǔ|five
六|liù|six
七|qī|seven
八|bā|eight
九|jiǔ|nine
十|shí|ten
零|líng|zero`.split("\n")) {
  const [forms, pinyin, meaning] = row.split("|");
  for (const word of forms.split("/")) basics.set(word, { word, pinyin, meaning });
}

/** Longest match at each character. Keep unknown Han visible, never replace it with a guess. */
export function readWords(text: string, local?: Dictionary) {
  const chars = Array.from(text);
  const unique = new Map<string, Word>();
  let line = "", separate = false;
  for (let i = 0; i < chars.length;) {
    if (!HAN.test(chars[i])) {
      line += chars[i++];
      separate = false;
      continue;
    }
    let item: Word | undefined;
    for (let n = Math.min(MAX_WORD, chars.length - i); n > 0; n--) {
      const part = chars.slice(i, i + n).join("");
      item = local?.get(part) ?? basics.get(part);
      if (item) break;
    }
    item ??= { word: chars[i], pinyin: "", meaning: "" };
    unique.set(item.word, item);
    line += (separate ? " " : "") + (item.pinyin || item.word);
    separate = true;
    i += Array.from(item.word).length;
  }
  return { line: unique.size ? line : "", words: [...unique.values()] };
}

/** Index transitions once so nested cues, gaps and backward seeks cost a binary search.
 *  Only keep two visible cues at a time, even for a pathological file with thousands of overlaps. */
export function secondTimeline(cues: readonly Cue[]) {
  const changes = cues.flatMap(source => {
    let cue = source;
    if (source.text.length > 512) {
      const end = /[\ud800-\udbff]/.test(source.text[510]) ? 510 : 511;
      cue = { ...source, text: source.text.slice(0, end) + "…" };
    }
    return [{ ms: cue.startMs, add: true, cue }, { ms: cue.endMs, add: false, cue }];
  })
    .sort((a, b) => a.ms - b.ms);
  const frames: { ms: number; lines: Cue[] }[] = [];
  const active = new Set<Cue>();
  for (let i = 0; i < changes.length; i++) {
    const { ms, add, cue } = changes[i];
    if (add) active.add(cue); else active.delete(cue);
    if (changes[i + 1]?.ms === ms) continue;
    const lines: Cue[] = [];
    for (const row of active) { lines.push(row); if (lines.length === 2) break; }
    frames.push({ ms, lines });
  }
  return (ms: number) => {
    let low = 0, high = frames.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (frames[mid].ms <= ms) low = mid + 1; else high = mid;
    }
    return { text: frames[low - 1]?.lines.map(cue => cue.text).join("\n") ?? "", next: frames[low]?.ms };
  };
}
