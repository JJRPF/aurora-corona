#version 450
layout(location = 0) out vec4 o;
void main() { o = vec4(0.1, 0.2, 0.3, 1.0) * (0.5 + 0.5 * sin(gl_FragCoord.x * 0.01)); }
