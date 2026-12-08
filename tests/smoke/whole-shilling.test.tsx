import { describe, it, expect } from 'vitest';
import { isWholeShillingAmount } from '@/lib/utils';

// M-Pesa STK push only accepts whole shillings; 16% VAT on most prices produces cents (it is whole only when the net price is a multiple of 25).
describe('isWholeShillingAmount', () => {
  it('accepts whole amounts', () => { expect(isWholeShillingAmount(1160)).toBe(true); expect(isWholeShillingAmount(0)).toBe(true); expect(isWholeShillingAmount(116000)).toBe(true); });
  it('rejects amounts with cents, including the common VAT case', () => {
    expect(isWholeShillingAmount(2720.2)).toBe(false);
    expect(isWholeShillingAmount(2345 * 1.16)).toBe(false);
    expect(isWholeShillingAmount(1000.01)).toBe(false);
  });
  it('is not fooled by floating-point error on amounts that should be whole', () => {
    expect(isWholeShillingAmount(0.1 * 3 * 10 + 0.0000000001)).toBe(true);
    expect(isWholeShillingAmount(1000 * 1.16)).toBe(true);
  });
  it('rejects non-numbers', () => { expect(isWholeShillingAmount(NaN)).toBe(false); expect(isWholeShillingAmount(Infinity)).toBe(false); });
});
