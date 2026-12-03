export interface FmRefuseOptions {
  remedy?: string;
  write?: boolean;
}

export function fmRefuseText(text: string): string;
export function fmRefuse(guardId: string, message: string, options?: FmRefuseOptions): string;
export { fmRefuse as fm_refuse };
