#version 450
layout(input_attachment_index = 0, set = 0, binding = 0) uniform subpassInput t;
layout(location = 0) out vec4 o;
void main() { o = subpassLoad(t) * 0.97 + vec4(0.01, 0.02, 0.03, 0.0); }
