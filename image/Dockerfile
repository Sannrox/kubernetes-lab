# Hayhooks plus the two Haystack integrations the lab pipelines import.
# Pipelines are not baked in: the Helm chart mounts them from a ConfigMap.
FROM deepset/hayhooks:v2.5.0
RUN pip install --no-cache-dir qdrant-haystack==14.0.0 ollama-haystack==7.1.1
