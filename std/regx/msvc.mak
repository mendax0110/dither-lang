all: impl_cppstd.obj

impl_cppstd.obj: impl_cppstd.cpp
	cl /EHsc /c impl_cppstd.cpp /Fo:impl_cppstd.obj
