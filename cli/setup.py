from setuptools import setup, find_packages

setup(
    name="platformctl",
    version="0.1.0",
    description="Paved Road Platform CLI for Ephemeral Environments",
    author="Platform Team",
    packages=find_packages(),
    py_modules=["platformctl"],
    install_requires=[
        "boto3>=1.28.0",
    ],
    entry_points={
        "console_scripts": [
            "platformctl=platformctl:main",
        ],
    },
    python_requires=">=3.8",
)
