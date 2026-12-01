// @vitest-environment jsdom
import React from 'react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { LoadErrorBanner } from './LoadErrorBanner';

afterEach(() => cleanup());

describe('LoadErrorBanner', () => {
  it('tidak menampilkan apa pun saat tidak ada galat', () => {
    const { container } = render(<LoadErrorBanner message={null} onRetry={() => {}} />);
    expect(container.innerHTML).toBe('');
  });

  it('menampilkan galat dan memanggil muat ulang', () => {
    const retry = vi.fn();
    render(<LoadErrorBanner message="permission denied" onRetry={retry} />);
    expect(screen.getByRole('alert').textContent).toMatch(/gagal dimuat/i);
    expect(screen.getByRole('alert').textContent).toContain('permission denied');
    fireEvent.click(screen.getByRole('button', { name: /coba lagi/i }));
    expect(retry).toHaveBeenCalledTimes(1);
  });
});
