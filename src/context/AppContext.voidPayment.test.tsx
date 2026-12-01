// @vitest-environment jsdom
import React from 'react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { act, renderHook, waitFor } from '@testing-library/react';

vi.mock('../lib/supabaseClient', () => ({ isSupabaseConfigured: true, supabase: {} }));

// "Server": status bayar dihitung di sisi server; test hanya meniru hasilnya setelah void_payment.
const h = vi.hoisted(() => ({
  role: 'admin' as string,
  voidError: null as null | string,
  server: {} as Record<string, any[]>,
}));

const paidServer = () => ({
  payments: [{ id: 'pay-1', code: 'PAY-1', invoiceNo: 'INV-1', customerId: 'c1', customerName: 'Toko A', amount: 1000, date: '2026-10-01', paymentMethod: 'Tunai' }],
  invoices: [{ id: 'inv-1', code: 'INV-1', soCode: 'SO-1', customerId: 'c1', customerName: 'Toko A', totalAmount: 1000, paidAmount: 1000, remainingAmount: 0, paymentStatus: 'Paid', status: 'Issued', items: [] }],
  receivables: [{ id: 'ar-1', invoiceNo: 'INV-1', customerId: 'c1', customerName: 'Toko A', total: 1000, paid: 1000, paidAmount: 1000, outstanding: 0, remainingAmount: 0, status: 'Paid' }],
});

vi.mock('../lib/db', () => ({
  fetchTable: vi.fn(async (table: string) => h.server[table] ?? []),
  upsertRow: vi.fn(async () => {}),
  upsertRowsInChunks: vi.fn(async () => {}),
  deleteRow: vi.fn(),
  deleteAllRows: vi.fn(),
  applyStockChanges: vi.fn(async () => {}),
  applyStockTransfer: vi.fn(async () => {}),
  createProductsWithOpeningStock: vi.fn(async () => {}),
  cancelInventoryInvoice: vi.fn(async () => {}),
  voidPayment: vi.fn(async (_kind: string, id: string) => {
    if (h.voidError) throw new Error(h.voidError);
    // meniru hasil server: pembayaran Voided, faktur & piutang terbuka lagi
    h.server.payments = h.server.payments.map((p) => (p.id === id ? { ...p, status: 'Voided', voidReason: 'salah input' } : p));
    h.server.invoices = h.server.invoices.map((i) => ({ ...i, paidAmount: 0, remainingAmount: i.totalAmount, paymentStatus: 'Unpaid' }));
    h.server.receivables = h.server.receivables.map((r) => ({ ...r, paid: 0, paidAmount: 0, outstanding: r.total, remainingAmount: r.total, status: 'Unpaid' }));
  }),
  persist: (promise: Promise<void>, onError: (m: string) => void) => { promise.catch((e) => onError(e instanceof Error ? e.message : 'gagal')); },
}));
vi.mock('./AuthContext', () => ({
  useAuth: () => ({ profile: { id: 'u1', full_name: 'Tester', role: h.role }, user: { id: 'u1' } }),
}));

import { AppProvider, useApp } from './AppContext';
import { voidPayment, cancelInventoryInvoice } from '../lib/db';

const wrapper = ({ children }: { children: React.ReactNode }) => <AppProvider>{children}</AppProvider>;

async function boot() {
  const hook = renderHook(() => useApp(), { wrapper });
  await waitFor(() => expect(hook.result.current.payments.length).toBe(1));
  return () => hook.result.current;
}

describe('batalkan pembayaran', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    h.role = 'admin';
    h.voidError = null;
    h.server = paidServer();
  });

  it('Admin: memanggil server lalu memuat ulang faktur & piutang dari server', async () => {
    const app = await boot();
    expect(app().invoices[0].paymentStatus).toBe('Paid');

    await act(async () => { await app().voidSalesPayment('pay-1', 'salah input'); });

    expect(voidPayment).toHaveBeenCalledWith('sales', 'pay-1', 'salah input');
    expect(app().payments[0].status).toBe('Voided');
    expect(app().invoices[0].paidAmount).toBe(0);
    expect(app().invoices[0].paymentStatus).toBe('Unpaid');
    expect(app().receivables[0].outstanding).toBe(1000);
  });

  it('bukan Admin: ditolak di klien, server tidak dipanggil', async () => {
    h.role = 'user';
    const app = await boot();
    await act(async () => { await app().voidSalesPayment('pay-1', 'iseng'); });
    expect(voidPayment).not.toHaveBeenCalled();
    expect(app().payments[0].status).toBeUndefined();
  });

  it('alasan kosong: tidak dikirim ke server', async () => {
    const app = await boot();
    await act(async () => { await app().voidSalesPayment('pay-1', '   '); });
    expect(voidPayment).not.toHaveBeenCalled();
  });

  it('server menolak: tampilan tidak berubah (tidak menebak hasil)', async () => {
    h.voidError = 'Hanya Admin yang dapat membatalkan pembayaran.';
    const app = await boot();
    await act(async () => { await app().voidSalesPayment('pay-1', 'salah input'); });
    expect(voidPayment).toHaveBeenCalledTimes(1);
    expect(app().payments[0].status).toBeUndefined();
    expect(app().invoices[0].paymentStatus).toBe('Paid');
  });

  it('faktur dengan pembayaran aktif tetap tidak bisa dibatalkan', async () => {
    const app = await boot();
    await act(async () => { await app().cancelSalesInvoice('inv-1', 'salah'); });
    expect(cancelInventoryInvoice).not.toHaveBeenCalled();
  });

  it('setelah pembayarannya dibatalkan, faktur bisa dibatalkan', async () => {
    const app = await boot();
    await act(async () => { await app().voidSalesPayment('pay-1', 'salah input'); });
    await act(async () => { await app().cancelSalesInvoice('inv-1', 'salah input, terbitkan ulang'); });
    expect(cancelInventoryInvoice).toHaveBeenCalledWith('sales', 'inv-1', 'salah input, terbitkan ulang');
    expect(app().invoices[0].status).toBe('Cancelled');
  });
});
