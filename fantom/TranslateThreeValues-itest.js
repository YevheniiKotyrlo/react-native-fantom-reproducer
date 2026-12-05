/**
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 *
 * @flow strict-local
 * @format
 */

import '@react-native/fantom/src/setUpDefaultReactNativeEnvironment';

import * as Fantom from '@react-native/fantom';
import * as React from 'react';
import {View} from 'react-native';

// The View's `transform` prop as the rendered output prints it, or undefined where the View holds no transform.
function renderedTransform(transform) {
  const root = Fantom.createRoot();
  Fantom.runTask(() => {
    root.render(
      <View collapsable={false} style={{width: 100, height: 100, transform}} />,
    );
  });
  const view = root.getRenderedOutput({props: ['^transform$']}).toJSONObject();
  return view.props.transform;
}

describe('a translate of three values', () => {
  it('moves the View as the same translate of two values does', () => {
    const twoValues = renderedTransform([{translate: [10, 20]}]);
    console.log(`translate: [10, 20] renders transform ${String(twoValues)}`);
    const threeValues = renderedTransform([{translate: [10, 20, 0]}]);
    console.log(`translate: [10, 20, 0] renders transform ${String(threeValues)}`);
    expect(typeof twoValues).toBe('string');
    expect(threeValues).toBe(twoValues);
  });

  it("keeps a string transform's translate3d() and the rotation before it", () => {
    const twoValues = renderedTransform('rotate(90deg) translate(10px, 20px)');
    console.log(
      `'rotate(90deg) translate(10px, 20px)' renders transform ${String(twoValues)}`,
    );
    const threeValues = renderedTransform(
      'rotate(90deg) translate3d(10px, 20px, 0px)',
    );
    console.log(
      `'rotate(90deg) translate3d(10px, 20px, 0px)' renders transform ${String(threeValues)}`,
    );
    expect(typeof twoValues).toBe('string');
    expect(threeValues).toBe(twoValues);
  });
});
