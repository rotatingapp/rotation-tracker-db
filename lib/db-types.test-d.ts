import { expectTypeOf, test } from 'vitest';
import type { Database } from '../types/db';

type Fns = Database['public']['Functions'];

// Generated types make every scalar return non-null. These functions can return NULL, so
// types/db.ts marks them by hand: re-apply this after `gen:types`.
test('set_manager_access returns null when access is turned on', () => {
  expectTypeOf<Fns['set_manager_access']['Returns']>().toEqualTypeOf<string | null>();
});
