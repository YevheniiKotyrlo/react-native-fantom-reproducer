/**
 * @flow strict-local
 * @format
 */

function add(a, b) {
  return a + b;
}

describe(add, () => {
  it(add, () => {
    expect(add(1, 2)).toBe(3);
  });
});
