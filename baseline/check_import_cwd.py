import framework.balancer.balancer as b
import framework.balancer.memory_perceptor as mp
print("balancer from:", b.__file__)
print("memory_perceptor from:", mp.__file__)
print("has SENTINEL:", "SENTINEL" in open(b.__file__, encoding="utf-8").read())
