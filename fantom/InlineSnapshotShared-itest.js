/**
 * @flow strict-local
 * @format
 */

function check(value) {
  expect(value).toMatchInlineSnapshot();
}

test('a', () => {
  check('a');
});

test('b', () => {
  check('b');
});
