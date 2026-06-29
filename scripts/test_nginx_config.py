#!/usr/bin/env python3
"""nginx.conf 结构校验测试 — 验证纯监控代理配置符合 spec"""
import re
import os
import unittest

def load_nginx_conf():
    conf_path = os.path.join(os.path.dirname(__file__), "..", "nginx.conf")
    with open(conf_path, "r") as f:
        return f.read()

class TestNginxConfig(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.conf = load_nginx_conf()

    def test_worker_connections(self):
        self.assertIn("worker_connections 8192", self.conf)

    def test_metrics_store_shared_dict(self):
        self.assertIn("lua_shared_dict metrics_store 10m", self.conf)

    def test_config_store_shared_dict(self):
        self.assertIn("lua_shared_dict config_store 1m", self.conf)

    def test_init_by_lua_file(self):
        self.assertIn("init_by_lua_file", self.conf)
        self.assertIn("init_by_lua.lua", self.conf)

    def test_init_worker_by_lua_file(self):
        self.assertIn("init_worker_by_lua_file", self.conf)
        self.assertIn("init_worker_by_lua.lua", self.conf)

    def test_access_by_lua_file(self):
        self.assertIn("access_by_lua_file", self.conf)
        self.assertIn("access_by_lua.lua", self.conf)

    def test_log_by_lua_file(self):
        self.assertIn("log_by_lua_file", self.conf)
        self.assertIn("log_by_lua.lua", self.conf)

    def test_log_format_defined(self):
        """log_format 应被正确定义"""
        self.assertIn("log_format json_log", self.conf)

    def test_log_format_no_undefined_variable(self):
        """log_format 不应引用未定义的 $log_json 变量"""
        self.assertNotIn("'$log_json'", self.conf)

    def test_stats_json_location_exact_match(self):
        self.assertIn("location = /stats.json", self.conf)
        self.assertIn("admin_locations.lua", self.conf)

    def test_metrics_location(self):
        """location = /metrics must exist (Prometheus format)."""
        self.assertIn("location = /metrics", self.conf)

    def test_listen_8000(self):
        self.assertIn("listen 8000", self.conf)

    def test_proxy_pass(self):
        self.assertIn("proxy_pass $vllm_backend", self.conf)

    def test_upstream_vllm_backend(self):
        self.assertIn("upstream vllm_backend", self.conf)
        self.assertIn("127.0.0.1:64000", self.conf)

    def test_proxy_read_timeout(self):
        self.assertIn("proxy_read_timeout 600s", self.conf)

    def test_proxy_buffering_off(self):
        self.assertIn("proxy_buffering off", self.conf)

    def test_proxy_cache_off(self):
        self.assertIn("proxy_cache off", self.conf)

    def test_gzip_off(self):
        self.assertIn("gzip off", self.conf)

    def test_keepalive_timeout(self):
        self.assertIn("keepalive_timeout 310", self.conf)

    def test_no_rate_limiting(self):
        """纯监控代理 — 不应有任何限流逻辑"""
        self.assertNotIn("limit_conn", self.conf)
        self.assertNotIn("limit_req", self.conf)

    def test_no_interception_return_429(self):
        """不应主动返回 429"""
        self.assertNotIn("429", self.conf)

    def test_sse_headers(self):
        """SSE 流式支持"""
        self.assertIn("X-Accel-Buffering no", self.conf)
        self.assertIn("proxy_http_version 1.1", self.conf)

    def test_lua_package_path_includes_conf(self):
        """确保 conf 目录在 lua_package_path 中"""
        match = re.search(r'lua_package_path\s+"[^"]*?/conf/[^"]*"', self.conf)
        self.assertIsNotNone(match, "conf dir should be in lua_package_path")

    def test_cors_not_blocked(self):
        """CORS 不应被拦截（无 deny all 在 stats.json 上）"""
        # location = /stats.json 上不应有 deny all
        match = re.search(r'location\s*=\s*/stats.json\s*\{[^}]*deny\s+all', self.conf, re.DOTALL)
        self.assertIsNone(match, "/stats.json should not have deny all")

if __name__ == "__main__":
    unittest.main(verbosity=2)
