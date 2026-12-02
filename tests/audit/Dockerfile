# pip-audit in a throwaway container over the requirements of the end-to-end
# runner; the build fails when it reports a vulnerability
FROM python:3.12-slim
ENV PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore
RUN pip install --no-cache-dir pip-audit
COPY --from=runner requirements.txt /audit/runner.txt
RUN pip-audit -r /audit/runner.txt
# the image is built for its audit step and never started
USER 65534:65534
