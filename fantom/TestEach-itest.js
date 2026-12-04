/**
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 *
 * @flow strict-local
 * @format
 */

test.each([
  [1, 1, 2],
  [2, 3, 5],
])('%i + %i = %i', (a, b, sum) => {
  expect(a + b).toBe(sum);
});

describe.each([{name: 'first'}, {name: 'second'}])('$name', ({name}) => {
  it('receives its row', () => {
    expect(['first', 'second']).toContain(name);
  });
});
