/**
 * LINE_PARSER — ถอดรหัสข้อความจากกลุ่ม LINE เป็นข้อมูลอุณหภูมิ PP-601
 * ฟังก์ชันล้วน (Pure Function) ทดสอบได้ง่ายและแม่นยำ
 */
import { nearestSlot, calcDiff, formatTime, readingId, shiftOf } from './shift-logic.js';
import { PUMP_TAGS } from './app-config.js';

const HOUR = 3600 * 1000;
const BKK_OFFSET = 7 * HOUR;

function bkkParts(ms) {
  const d = new Date(ms + BKK_OFFSET);
  return {
    y: d.getUTCFullYear(),
    mo: d.getUTCMonth() + 1,
    d: d.getUTCDate(),
    h: d.getUTCHours(),
    mi: d.getUTCMinutes(),
  };
}

/**
 * วิเคราะห์และแยกแยะข้อความจากแชต LINE
 * @param {string} text - ข้อความที่ผู้ใช้พิมพ์ในกลุ่ม
 * @param {number} refDateMs - เวลาที่ได้รับข้อความ (ms)
 * @returns {object} ผลการสกัดข้อมูล
 */
export function parseLineMessage(text, refDateMs = Date.now()) {
  if (typeof text !== 'string') return { isPumpReport: false };
  const cleaned = text.trim();
  if (!cleaned) return { isPumpReport: false };

  // ตรวจจับคำสั่งบอท (Bot Commands)
  const lower = cleaned.toLowerCase();
  if (/^[/]?(?:status|สถานะ|สรุป|ปั๊ม)$/i.test(lower)) {
    return {
      isPumpReport: false,
      isCommand: true,
      command: 'status',
      replyText: 'กำลังตรวจสอบสถานะปั๊ม PP-601 ล่าสุด...',
    };
  }
  if (/^[/]?(?:help|วิธีใช้|คำสั่ง|เมนู)$/i.test(lower)) {
    return {
      isPumpReport: false,
      isCommand: true,
      command: 'help',
      replyText: [
        '📖 วิธีใช้งานบอท Monitor PP-601:',
        '1. ส่งค่าอุณหภูมิ เช่น:',
        '   10:00',
        '   A',
        '   Temp 111',
        '   (PP-601A/C Out และ PP-601B In/Out ดึงจาก PI อัตโนมัติ)',
        '2. คำสั่งพิเศษ:',
        '   • พิมพ์ "status" หรือ "สรุป" เพื่อดูค่าล่าสุด',
        '   • พิมพ์ "help" เพื่อดูวิธีใช้งาน',
        '🌐 เว็บแอป: https://monitor-pp-601.supasiao.workers.dev',
      ].join('\n'),
    };
  }

  // ตรวจสอบเบื้องต้น: ต้องมีรูปแบบตัวเลขคู่ เช่น 108/65 หรือตัวเลขเดี่ยวคู่กับปั๊ม เช่น B 115 หรือ A\nTemp 111
  const tempPairRegex = /\b(\d{2,3}(?:\.\d+)?)\s*[/]\s*(\d{2,3}(?:\.\d+)?)\b/;
  const tempSingleRegex = /(?:PP[- ]?601\s*|\b)[ABC]\b(?:[^\n\d]*|\s*(?:temp(?:\s*gauge)?|(?:TG|TI)(?:-\d{4}[ABC]?)?)\s*[:=]?\s*)(\d{2,3}(?:\.\d+)?)\b/i;
  if (!tempPairRegex.test(cleaned) && !tempSingleRegex.test(cleaned)) {
    return { isPumpReport: false };
  }

  // 1. สกัดเวลาจากข้อความ (เช่น 22:00, 07:00, 19.30)
  const timeMatch = /(?:^|\s)(\d{1,2})[:.](\d{2})(?:\s*(?:น\.?|hrs?))?/i.exec(cleaned);
  let slotTime;

  if (timeMatch) {
    const h = parseInt(timeMatch[1], 10);
    const mi = parseInt(timeMatch[2], 10);
    const bp = bkkParts(refDateMs);

    // Candidates: รองรับ 12-hour format ambiguity
    // เช่น พิมพ์ 1:00 ช่วงบ่าย (รอบ 13:00), 4:00 ช่วงเย็น (รอบ 16:00), 7:00 ช่วงค่ำ (รอบ 19:00), 10:00 ช่วงดึก (รอบ 22:00)
    const candidateHours = (h <= 12 && h > 0) ? [h, (h + 12) % 24] : [h];

    let bestMs = null;
    let minDiff = Infinity;

    // ลอง candidate hours ทั้งวันนี้ วันวาน (-24h สำหรับส่งข้ามเที่ยงคืน) และวันพรุ่งนี้ (+24h)
    for (const ch of candidateHours) {
      const baseMs = Date.UTC(bp.y, bp.mo - 1, bp.d, ch - 7, mi);
      for (const offset of [-24 * HOUR, 0, 24 * HOUR]) {
        const t = baseMs + offset;
        // Future Safety Guard: ห้ามลอยไปในอนาคตเกิน 1.5 ชม. (ไม่มีใครจดอุณหภูมิล่วงหน้า)
        if (t > refDateMs + 1.5 * HOUR) continue;
        const diff = Math.abs(refDateMs - t);
        if (diff < minDiff) {
          minDiff = diff;
          bestMs = t;
        }
      }
    }

    slotTime = nearestSlot(bestMs ?? refDateMs);
  } else {
    slotTime = nearestSlot(refDateMs);
  }

  // 2. สกัดข้อมูลแยกตามปั๊ม A, B, C
  // รองรับรูปแบบ:
  //   A \n Temp 125/77
  //   A \n Temp gauge = 108/65
  //   PP-601A: 115/88 (หมายเหตุ)
  //   C 128/105
  const pumpPattern = /(?:PP[- ]?601\s*|\b)([ABC])\b[\s:=]*(?:\d{1,2}[:.]\d{2}(?:\s*(?:น\.?|hrs?))?)?[\s:=]*(?:(?:temp(?:\s*gauge)?|TG(?:-\d{4})?)\s*[:=]?\s*|\s*)(\d{2,3}(?:\.\d+)?)\s*[/]\s*(\d{2,3}(?:\.\d+)?)(?:[^\n()]*\(([^)]+)\))?/gi;

  const readings = [];
  let match;

  while ((match = pumpPattern.exec(cleaned)) !== null) {
    const pump = match[1].toUpperCase();
    const tg3602 = parseFloat(match[2]);
    const tg3603 = parseFloat(match[3]);
    const note = (match[4] ?? '').trim().slice(0, 200);

    // ตรวจสอบช่วงอุณหภูมิที่สมเหตุสมผล
    if (tg3602 >= 0 && tg3602 <= 300 && tg3603 >= 0 && tg3603 <= 300) {
      readings.push({
        id: readingId(pump, slotTime),
        pump,
        slotTime,
        shiftId: shiftOf(slotTime),
        tg3602,
        tg3603,
        diff: calcDiff(tg3602, tg3603),
        note,
      });
    }
  }

  // รองรับปั๊มที่มีค่าเดี่ยว (เช่น A\nTemp 111 หรือ B 115)
  const foundPumps = new Set(readings.map((r) => r.pump));
  const singlePattern = /(?:PP[- ]?601\s*|\b)([ABC])\b[\s:=]*(?:\d{1,2}[:.]\d{2}(?:\s*(?:น\.?|hrs?))?)?[\s:=]*(?:(?:temp(?:\s*gauge)?|(?:TG|TI)(?:-\d{4}[ABC]?)?)\s*[:=]?\s*|\s*)(\d{2,3}(?:\.\d+)?)(?!\s*[/])(?:[^\n()]*\(([^)]+)\))?/gi;

  let singleMatch;
  while ((singleMatch = singlePattern.exec(cleaned)) !== null) {
    const pump = singleMatch[1].toUpperCase();
    if (foundPumps.has(pump)) continue;
    const tg3602 = parseFloat(singleMatch[2]);
    const note = (singleMatch[3] ?? '').trim().slice(0, 200);

    if (tg3602 >= 0 && tg3602 <= 300) {
      foundPumps.add(pump);
      readings.push({
        id: readingId(pump, slotTime),
        pump,
        slotTime,
        shiftId: shiftOf(slotTime),
        tg3602,
        tg3603: null,
        diff: null,
        note,
      });
    }
  }

  if (readings.length === 0) {
    return { isPumpReport: false };
  }

  // เรียงตามปั๊ม A, B, C
  readings.sort((a, b) => a.pump.localeCompare(b.pump));

  // 3. ร่างข้อความตอบกลับยืนยัน (Confirmation Reply)
  const timeStr = formatTime(slotTime);
  const lines = [
    `✓ บันทึกค่า PP-601 รอบ ${timeStr} เรียบร้อย`,
    ...readings.map((r) => {
      const noteStr = r.note ? ` (${r.note})` : '';
      const outTag = PUMP_TAGS[r.pump]?.out || 'TG-3603';
      if (r.tg3603 == null) {
        return `• PP-601${r.pump}: ${r.tg3602}/- (รอ PI ${outTag})${noteStr}`;
      }
      return `• PP-601${r.pump}: ${r.tg3602}/${r.tg3603} (Diff ${r.diff})${noteStr}`;
    }),
  ];

  // ตรวจเตือนเกณฑ์ (Temp out < 70 หรือ Diff < 20)
  const alarms = [];
  for (const r of readings) {
    const outTag = PUMP_TAGS[r.pump]?.out || 'TG-3603';
    if (r.tg3603 != null && r.tg3603 < 70) alarms.push(`⚠ PP-601${r.pump} ${outTag} ต่ำกว่าเกณฑ์ (${r.tg3603} < 70 °C)`);
    if (r.diff != null && r.diff < 20) alarms.push(`⚠ PP-601${r.pump} Diff ต่ำกว่าเกณฑ์ (${r.diff} < 20 °C)`);
  }

  if (alarms.length > 0) {
    lines.push('', ...alarms);
  }

  return {
    isPumpReport: true,
    ok: true,
    slotTime,
    readings,
    replyText: lines.join('\n'),
  };
}

/**
 * ตรวจสอบลายเซ็น HMAC-SHA256 จาก LINE Webhook
 * @param {string} body - Request body แบบ Raw Text
 * @param {string} signature - ค่าจาก Header x-line-signature
 * @param {string} channelSecret - Channel Secret จาก LINE Console
 */
export async function verifyLineSignature(body, signature, channelSecret) {
  if (!signature || !channelSecret) return false;
  try {
    const enc = new TextEncoder();
    const key = await crypto.subtle.importKey(
      'raw',
      enc.encode(channelSecret),
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['sign'],
    );
    const sigBytes = await crypto.subtle.sign('HMAC', key, enc.encode(body));
    const computed = btoa(String.fromCharCode(...new Uint8Array(sigBytes)));
    return computed === signature;
  } catch {
    return false;
  }
}

