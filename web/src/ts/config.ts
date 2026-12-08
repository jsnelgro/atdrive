// Settings fixed at build time. `VITE_PLC_URL` points at another PLC directory (a local one, for
// the end-to-end tests).
export const config = {
  plcUrl: (import.meta.env.VITE_PLC_URL as string | undefined) ?? 'https://plc.directory',
}
