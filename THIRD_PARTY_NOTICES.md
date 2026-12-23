# Source provenance

This native implementation translates the radio protocol and session behavior
from [Icom Remote Next](https://github.com/jeffreycentex/icom-remote-client-next),
reference commit fd199fefeae0649e1e0f998c8ad60f4437bedf58, GPL-3.0-or-later.
The desktop application remains a separate project.

## kappanhang

The Swift protocol implementation derives from the Python port of the RS-BA1 protocol implementation in
[kappanhang](https://github.com/nonoo/kappanhang) (packet layouts, login
sequence, sequence/retransmit handling, passcode table). The tests use a radio
capture published in kappanhang's source.

```
MIT License

Copyright (c) 2020 Norbert Varga HA2NON, Akos Marton ES1AKOS

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

/Icom is a registered trademark of Icom Incorporated (Japan)/
```

The passcode algorithm is credited by kappanhang to W6EL.

## wfview

[wfview](https://wfview.org) (GPL-3.0) was used as a reference to validate
protocol behavior. No wfview code is included.


No third-party modem implementation is included.
