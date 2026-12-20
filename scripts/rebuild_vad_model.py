#!/usr/bin/env python3
"""Rebuild the pinned Silero streaming CoreML model (not part of app builds).

Use Python 3.11, torch==2.1.2, numpy==1.26.4, coremltools==9.0.
Pass a checkout of snakers4/silero-vad at the revision in SileroVAD.json.
Weights retain the upstream MIT license. See docs/original-audio-vad.md.
"""
import argparse
import hashlib
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--upstream', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    import numpy as np
    import torch
    import coremltools as ct
    torch.set_num_threads(1)
    source = args.upstream / 'src/silero_vad/data/silero_vad.jit'
    digest = hashlib.sha256(source.read_bytes()).hexdigest()
    if digest != 'e1122837f4154c511485fe0b9c64455f7b929c96fbb8d79fbdb336383ebd3720':
        raise ValueError('Expected the pinned Silero 6.2.1 TorchScript weights')
    print('Upstream SHA-256:', digest)
    original = torch.jit.load(str(source)).eval()
    weights = original._model.state_dict()

    class Streaming(torch.nn.Module):
        def __init__(self):
            super().__init__()
            for index, (name, value) in enumerate(weights.items()):
                self.register_buffer('w' + str(index), value)
            self.keys = list(weights)

        def weight(self, name):
            return getattr(self, 'w' + str(self.keys.index(name)))

        def forward(self, audio, h, c):
            f = torch.nn.functional
            x = f.conv1d(f.pad(audio, (0, 64), mode='reflect'),
                         self.weight('stft.forward_basis_buffer'), stride=128)
            x = torch.sqrt(x[:, :129] ** 2 + x[:, 129:] ** 2)
            for i, stride in enumerate((1, 2, 2, 1)):
                prefix = 'encoder.' + str(i) + '.reparam_conv.'
                x = torch.relu(f.conv1d(x, self.weight(prefix + 'weight'),
                                       self.weight(prefix + 'bias'), stride=stride, padding=1))
            x = x.squeeze(-1)
            gates = f.linear(x, self.weight('decoder.rnn.weight_ih'), self.weight('decoder.rnn.bias_ih'))
            gates = gates + f.linear(h, self.weight('decoder.rnn.weight_hh'), self.weight('decoder.rnn.bias_hh'))
            i, forget, g, o = gates.chunk(4, dim=1)
            cell = torch.sigmoid(forget) * c + torch.sigmoid(i) * torch.tanh(g)
            hidden = torch.sigmoid(o) * torch.tanh(cell)
            probability = torch.sigmoid(f.conv1d(torch.relu(hidden).unsqueeze(-1),
                        self.weight('decoder.decoder.2.weight'), self.weight('decoder.decoder.2.bias'))).reshape(1)
            return probability, hidden, cell

    model = Streaming().eval()
    inputs = (torch.zeros(1, 1, 576), torch.zeros(1, 128), torch.zeros(1, 128))
    # Verify the explicit-state form before conversion, including nonzero memory.
    torch.manual_seed(42)
    for _ in range(20):
        audio, h, c = torch.randn(1, 1, 576) * .1, torch.randn(1, 128), torch.randn(1, 128)
        with torch.no_grad():
            expected, state = original._model(audio.squeeze(1), torch.stack((h, c)))
            p, hn, cn = model(audio, h, c)
        assert torch.allclose(expected.reshape(1), p, atol=1e-6)
        assert torch.allclose(state, torch.stack((hn, cn)), atol=2e-6)
    traced = torch.jit.trace(model, inputs)
    converted = ct.convert(traced, convert_to='neuralnetwork',
        inputs=[ct.TensorType(name='audio', shape=(1, 1, 576), dtype=np.float32),
                ct.TensorType(name='h', shape=(1, 128), dtype=np.float32),
                ct.TensorType(name='c', shape=(1, 128), dtype=np.float32)],
        outputs=[ct.TensorType(name='probability'), ct.TensorType(name='h_out'), ct.TensorType(name='c_out')],
        minimum_deployment_target=ct.target.macOS11,
        compute_units=ct.ComputeUnit.CPU_ONLY)
    converted.author = 'Silero Team; CoreML adapter by Metaxy'
    converted.license = 'MIT (Silero weights); GPL-3.0-only (Metaxy conversion script)'
    converted.short_description = 'Silero VAD 6.2.1; 512 new 16 kHz samples plus 64 preceding samples; explicit recurrent state; FP32'
    converted.save(str(args.output))
    print('CoreML SHA-256:', hashlib.sha256(args.output.read_bytes()).hexdigest())


if __name__ == '__main__':
    main()
