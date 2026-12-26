import { describe, it, expect, vi, beforeEach } from 'vitest';
import worker, { saveToD1 } from '../src/worker.js';
import { createLocalRepo } from '../src/modules/repo-local.js';

describe('Cloudflare D1 Integration & Sync', () => {
  beforeEach(() => {
    localStorage.clear();
    vi.restoreAllMocks();
  });

  it('saveToD1: สร้าง Batch Statement และ Bind ค่าครบถ้วน', async () => {
    const executed = [];
    const mockDb = {
      prepare: vi.fn((sql) => ({
        bind: vi.fn((...args) => ({ sql, args })),
      })),
      batch: vi.fn(async (statements) => {
        executed.push(...statements);
        return statements.map(() => ({ success: true }));
      }),
    };

    const mockReadings = [
      {
        id: '2026-10-28_22-00_A',
        pump: 'A',
        slotTime: 1793209200000,
        shiftId: '2026-10-28-N',
        tg3602: 125,
        tg3603: 77,
        diff: 48,
        note: 'ปกติ',
        recordedBy: 'LINE Bot',
      },
      {
        id: '2026-10-28_22-00_C',
        pump: 'C',
        slotTime: 1793209200000,
        shiftId: '2026-10-28-N',
        tg3602: 128,
        tg3603: 94,
        diff: 34,
        note: '',
        recordedBy: 'LINE Bot',
      },
    ];

    await saveToD1(mockReadings, mockDb);

    expect(mockDb.prepare).toHaveBeenCalledTimes(1);
    expect(mockDb.batch).toHaveBeenCalledTimes(1);
    expect(executed.length).toBe(2);
    expect(executed[0].args[0]).toBe('2026-10-28_22-00_A');
    expect(executed[0].args[1]).toBe('A');
    expect(executed[0].args[4]).toBe(125);
    expect(executed[0].args[5]).toBe(77);
    expect(executed[0].args[6]).toBe(48);
  });

  it('saveToD1: รองรับ partial reading โดย bind ค่า null ลง D1 อย่างถูกต้อง', async () => {
    const executed = [];
    const mockDb = {
      prepare: vi.fn((sql) => ({
        bind: vi.fn((...args) => ({ sql, args })),
      })),
      batch: vi.fn(async (statements) => {
        executed.push(...statements);
        return statements.map(() => ({ success: true }));
      }),
    };

    const partialReading = [
      {
        id: 'B_202611102200',
        pump: 'B',
        slotTime: 1793209200000,
        shiftId: '2026-11-10_N',
        tg3602: 115,
        tg3603: null,
        diff: null,
        note: '',
        recordedBy: 'LINE Bot',
      },
    ];

    await saveToD1(partialReading, mockDb);
    expect(executed.length).toBe(1);
    expect(executed[0].args[4]).toBe(115);
    expect(executed[0].args[5]).toBeNull();
    expect(executed[0].args[6]).toBeNull();
  });

  it('saveToD1: คำนวณ diff อัตโนมัติตั้งแต่ตอน INSERT เมื่อมีทั้ง tg3602 และ tg3603 แต่ไม่ได้ส่ง diff มา', async () => {
    const executed = [];
    const mockDb = {
      prepare: vi.fn((sql) => ({
        bind: vi.fn((...args) => ({ sql, args })),
      })),
      batch: vi.fn(async (statements) => {
        executed.push(...statements);
        return statements.map(() => ({ success: true }));
      }),
    };

    await saveToD1([
      {
        id: 'B_202612261000',
        pump: 'B',
        slotTime: 1798254000000,
        shiftId: '2026-12-26_D',
        tg3602: 96.4,
        tg3603: 84.8,
        recordedBy: 'PI DataLink',
      },
    ], mockDb);

    expect(executed).toHaveLength(1);
    expect(executed[0].args[4]).toBe(96.4);
    expect(executed[0].args[5]).toBe(84.8);
    expect(executed[0].args[6]).toBe(11.6);
  });

  it('repo-local syncD1: ดึงข้อมูลจาก /api/readings แล้วผสานเข้า IndexedDB/LocalStorage สำเร็จ', async () => {
    const mockApiResponse = {
      ok: true,
      count: 2,
      readings: [
        {
          id: '2026-10-28_22-00_A',
          pump: 'A',
          slotTime: 1793209200000,
          shiftId: '2026-10-28-N',
          tg3602: 125,
          tg3603: 77,
          diff: 48,
          note: '',
          recordedBy: 'LINE Bot',
          updatedAt: 1793209210000,
        },
      ],
    };

    // จำลอง fetch API
    global.fetch = vi.fn().mockResolvedValue({
      ok: true,
      json: async () => mockApiResponse,
    });

    const repo = createLocalRepo();
    const synced = await repo.syncD1();

    expect(synced).toBe(true);
    expect(repo.hasD1).toBe(true);

    const readings = await repo.getReadings(1793200000000, 1793300000000);
    expect(readings.length).toBe(1);
    expect(readings[0].id).toBe('2026-10-28_22-00_A');
    expect(readings[0].tg3602).toBe(125);
    expect(readings[0].tg3603).toBe(77);
    expect(readings[0].diff).toBe(48);
  });

  it('worker fetch: จัดการ /api/state GET และ POST ลง D1 สำเร็จ', async () => {
    let savedState = null;
    const mockDb = {
      prepare: vi.fn((sql) => ({
        bind: vi.fn((...args) => ({
          run: vi.fn(async () => {
            savedState = { key: args[0], value: args[1], updatedBy: args[2], updatedAt: args[3] };
            return { success: true };
          }),
        })),
        all: vi.fn(async () => ({
          results: savedState ? [savedState] : [],
        })),
      })),
    };

    // 1. POST /api/state
    const postReq = new Request('https://test.workers.dev/api/state', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ key: 'status', value: JSON.stringify({ A: 'RUN', B: 'STANDBY', C: 'RUN' }), updatedBy: 'Supasit' }),
    });
    const postRes = await worker.fetch(postReq, { DB: mockDb }, {});
    expect(postRes.status).toBe(200);
    const postJson = await postRes.json();
    expect(postJson.ok).toBe(true);
    expect(savedState.key).toBe('status');
    expect(savedState.updatedBy).toBe('Supasit');

    // 2. GET /api/state
    const getReq = new Request('https://test.workers.dev/api/state', { method: 'GET' });
    const getRes = await worker.fetch(getReq, { DB: mockDb }, {});
    expect(getRes.status).toBe(200);
    const getJson = await getRes.json();
    expect(getJson.ok).toBe(true);
    expect(getJson.state.status).toBeDefined();
    expect(JSON.parse(getJson.state.status.value).B).toBe('STANDBY');
  });

  it('worker fetch: จัดการ /api/events GET และ POST ลง D1 สำเร็จ', async () => {
    let savedEvent = null;
    const mockDb = {
      prepare: vi.fn((sql) => ({
        bind: vi.fn((...args) => ({
          run: vi.fn(async () => {
            savedEvent = { id: args[0], type: args[1], at: args[2], pump: args[3], target: args[4], endAt: args[5], note: args[6], by: args[7], endedBy: args[8], createdAt: args[9] };
            return { success: true };
          }),
        })),
        all: vi.fn(async () => ({
          results: savedEvent ? [savedEvent] : [],
        })),
      })),
    };

    // 1. POST /api/events
    const postReq = new Request('https://test.workers.dev/api/events', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ id: 'ev_123', type: 'switch', at: 1793200000000, pump: 'B', by: 'Supasit' }),
    });
    const postRes = await worker.fetch(postReq, { DB: mockDb }, {});
    expect(postRes.status).toBe(200);
    const postJson = await postRes.json();
    expect(postJson.ok).toBe(true);
    expect(savedEvent.id).toBe('ev_123');

    // 2. GET /api/events
    const getReq = new Request('https://test.workers.dev/api/events', { method: 'GET' });
    const getRes = await worker.fetch(getReq, { DB: mockDb }, {});
    expect(getRes.status).toBe(200);
    const getJson = await getRes.json();
    expect(getJson.ok).toBe(true);
    expect(getJson.events.length).toBe(1);
    expect(getJson.events[0].id).toBe('ev_123');
  });

  it('saveToD1: บันทึกสถานะ voided และ voidedBy ลง D1 ได้ถูกต้อง', async () => {
    const executed = [];
    const mockDb = {
      prepare: vi.fn((sql) => ({
        bind: vi.fn((...args) => ({ sql, args })),
      })),
      batch: vi.fn(async (statements) => {
        executed.push(...statements);
        return statements.map(() => ({ success: true }));
      }),
    };

    const voidReading = [
      {
        id: '2026-10-28_22-00_A',
        pump: 'A',
        slotTime: 1793209200000,
        shiftId: '2026-10-28-N',
        tg3602: 125,
        tg3603: 77,
        diff: 48,
        note: 'ยกเลิก',
        recordedBy: 'Supasit',
        voided: true,
        voidedBy: 'Supasit',
      },
    ];

    await saveToD1(voidReading, mockDb);
    expect(executed.length).toBe(1);
    expect(executed[0].args[0]).toBe('2026-10-28_22-00_A');
    expect(executed[0].args[9]).toBe(1); // voided = 1
    expect(executed[0].args[10]).toBe('Supasit'); // voidedBy
  });

  it('repo-local voidReading: ปรับสถานะ voided: true และส่ง POST ซิงก์ขึ้น D1', async () => {
    let postedBody = null;
    global.fetch = vi.fn().mockImplementation((url, opts) => {
      if (url === '/api/readings' && opts?.method === 'POST') {
        postedBody = JSON.parse(opts.body);
        return Promise.resolve({ ok: true, json: async () => ({ ok: true }) });
      }
      return Promise.resolve({ ok: true, json: async () => ({ ok: true, readings: [] }) });
    });

    const repo = createLocalRepo();
    await repo.saveReading({
      id: 'test_reading_1',
      pump: 'A',
      slotTime: 1793209200000,
      tg3602: 180,
      tg3603: 200,
    });

    await repo.voidReading('test_reading_1', 'พี่ A');

    const readings = await repo.getReadings(1793200000000, 1793300000000);
    const target = readings.find((r) => r.id === 'test_reading_1');
    expect(target).toBeDefined();
    expect(target.voided).toBe(true);
    expect(target.voidedBy).toBe('พี่ A');
    expect(postedBody).toBeDefined();
    expect(postedBody.id).toBe('test_reading_1');
    expect(postedBody.voided).toBe(true);
  });

  it('repo-local syncD1: รักษาสถานะ voided: true ไม่ให้ข้อมูลที่ยกเลิกฟื้นคืนชีพ', async () => {
    const mockApiResponse = {
      ok: true,
      count: 1,
      readings: [
        {
          id: 'test_voided_row',
          pump: 'B',
          slotTime: 1793209200000,
          shiftId: '2026-10-28-N',
          tg3602: 150,
          tg3603: 160,
          voided: 1,
          voidedBy: 'พี่ A',
          updatedAt: 1793209250000,
        },
      ],
    };

    global.fetch = vi.fn().mockResolvedValue({
      ok: true,
      json: async () => mockApiResponse,
    });

    const repo = createLocalRepo();
    await repo.syncD1();

    const readings = await repo.getReadings(1793200000000, 1793300000000);
    expect(readings.length).toBe(1);
    expect(readings[0].id).toBe('test_voided_row');
    expect(readings[0].voided).toBe(true);
  });
});
