import React from 'react';
import { AlertTriangle, RefreshCw } from 'lucide-react';

/**
 * Tampil bila pemuatan data perusahaan dari server gagal. Tanpa ini, daftar yang
 * kosong akan terbaca sebagai "belum ada data" padahal sebenarnya gagal dimuat.
 */
export const LoadErrorBanner: React.FC<{ message: string | null; onRetry: () => void }> = ({ message, onRetry }) => {
  if (!message) return null;
  return (
    <div
      role="alert"
      className="bg-rose-600 text-white text-xs sm:text-sm font-medium px-4 py-2 flex items-center gap-2"
    >
      <AlertTriangle className="w-4 h-4 shrink-0" />
      <span className="min-w-0">
        Data gagal dimuat dari server, jadi daftar di layar bisa kosong atau tidak lengkap. Jangan input data baru dulu.
        <span className="opacity-80"> ({message})</span>
      </span>
      <button onClick={onRetry} className="ml-auto underline font-bold shrink-0 inline-flex items-center gap-1">
        <RefreshCw className="w-3.5 h-3.5" /> Coba lagi
      </button>
    </div>
  );
};
